import Cairo from 'cairo';
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import Pango from 'gi://Pango';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const HOME_DIR = GLib.get_home_dir() || '';
const MAX_HISTORY_POINTS = 24;
const INLINE_PORTS_BUDGET_PX = 184;
const EXPANDED_PORTS_PER_ROW = 4;
const OPEN_POLL_MS = 2500;
const CONFIRM_TIMEOUT_MS = 3000;
const MONITOR_DEBOUNCE_MS = 120;
const LIST_TIMEOUT_SEC = 4;
const ACTION_TIMEOUT_SEC = 6;

function readSystemTotalRamMb() {
    try {
        const [ok, bytes] = GLib.file_get_contents('/proc/meminfo');
        if (ok && bytes) {
            const text = new TextDecoder().decode(bytes);
            const m = text.match(/^MemTotal:\s+(\d+)\s+kB/m);
            if (m) {
                return Math.max(1024, Math.round(Number(m[1]) / 1024));
            }
        }
    } catch (_) {}
    return 16384;
}

const SYSTEM_TOTAL_RAM_MB = readSystemTotalRamMb();

function getUnixUid() {
    try {
        const creds = new Gio.Credentials();
        const uid = creds.get_unix_user();
        if (typeof uid === 'number' && uid >= 0) return uid;
    } catch (_) {}
    return 1000;
}

function getRuntimeDir() {
    const xdgRuntime = (GLib.getenv('XDG_RUNTIME_DIR') || '').trim();
    if (xdgRuntime) {
        return `${xdgRuntime}/pocketd`;
    }
    return `/tmp/pocketd-${getUnixUid()}`;
}

function getSocketPath() {
    return `${getRuntimeDir()}/pocketd.sock`;
}

function shortenHome(text) {
    if (!text || !HOME_DIR) return text || '';
    if (text === HOME_DIR) return '~';
    return text.split(HOME_DIR).join('~');
}

function formatCompactMemory(mb) {
    if (!mb || mb <= 0) return '0M';
    if (mb >= 1024) return `${(mb / 1024).toFixed(1)}G`;
    if (mb >= 10) return `${Math.round(mb)}M`;
    return `${mb.toFixed(1)}M`;
}

function formatUptime(sec) {
    if (!sec || sec < 0) return '0s';
    const d = Math.floor(sec / 86400);
    const h = Math.floor((sec % 86400) / 3600);
    const m = Math.floor((sec % 3600) / 60);
    const s = Math.floor(sec % 60);
    if (d > 0) return `${d}d ${h}h`;
    if (h > 0) return `${h}h ${m}m`;
    if (m > 0) return `${m}m ${s}s`;
    return `${s}s`;
}

function formatStoppedAgo(stoppedAtSec) {
    if (!stoppedAtSec || stoppedAtSec <= 0) return '';
    const diff = Math.max(0, Math.floor(Date.now() / 1000) - stoppedAtSec);
    if (diff < 60) return '刚刚';
    if (diff < 3600) return `${Math.floor(diff / 60)}m 前`;
    if (diff < 86400) return `${Math.floor(diff / 3600)}h 前`;
    return `${Math.floor(diff / 86400)}d 前`;
}

function estimatePortChipWidth(port) {
    return 24 + String(port).length * 6.5;
}

function formatExtraInfo(svc) {
    const parts = [];
    const shortCwd = shortenHome((svc.cwd || '').trim());

    if (svc.status === 'running') {
        parts.push(formatUptime(svc.uptime_sec));
        if (svc.custom_name) {
            const shortCmd = shortenHome((svc.cmd || '').trim());
            if (shortCmd) parts.push(shortCmd);
        }
        if ((svc.proc_count || 0) > 1) {
            parts.push(`${svc.proc_count} 进程`);
        }
        if (svc.pid > 0) {
            parts.push(`PID ${svc.pid}`);
        }
    } else if (svc.status === 'crashed') {
        parts.push(`异常 (${svc.exit_code ?? '?'})`);
        const ago = formatStoppedAgo(svc.stopped_at);
        if (ago) parts.push(ago);
    } else if (svc.status === 'exited') {
        parts.push(`已完成 (${svc.exit_code ?? 0})`);
        const ago = formatStoppedAgo(svc.stopped_at);
        if (ago) parts.push(ago);
    } else {
        parts.push('已停止');
        const ago = formatStoppedAgo(svc.stopped_at);
        if (ago) parts.push(ago);
    }

    if (shortCwd) {
        parts.push(shortCwd);
    }

    return parts.join(' · ');
}

function getCardTitle(svc) {
    if (svc.custom_name && svc.name) {
        return svc.name;
    }
    return shortenHome((svc.cmd || '').trim()) || svc.name || `Service #${svc.id}`;
}

function isDaemonOfflineError(err) {
    if (!err) return false;
    try {
        if (err.matches && (
            err.matches(Gio.IOErrorEnum, Gio.IOErrorEnum.NOT_FOUND) ||
            err.matches(Gio.IOErrorEnum, Gio.IOErrorEnum.CONNECTION_REFUSED)
        )) {
            return true;
        }
    } catch (_) {}
    const msg = `${err.message || err}`;
    return msg.includes('No such file') || msg.includes('Connection refused');
}

function sendSocketRequest(payload, {timeoutSec = LIST_TIMEOUT_SEC, cancellable = null} = {}) {
    return new Promise((resolve, reject) => {
        const sockPath = getSocketPath();
        const address = Gio.UnixSocketAddress.new(sockPath);
        const client = new Gio.SocketClient();
        client.set_timeout(timeoutSec);

        const reqCancel = new Gio.Cancellable();
        let parentCancelId = 0;
        let timeoutId = 0;
        let settled = false;

        if (cancellable) {
            if (cancellable.is_cancelled()) {
                reqCancel.cancel();
            } else {
                parentCancelId = cancellable.connect(() => {
                    reqCancel.cancel();
                });
            }
        }

        const cleanup = () => {
            if (timeoutId) {
                GLib.source_remove(timeoutId);
                timeoutId = 0;
            }
            if (parentCancelId && cancellable) {
                cancellable.disconnect(parentCancelId);
                parentCancelId = 0;
            }
        };

        const finishResolve = val => {
            if (settled) return;
            settled = true;
            cleanup();
            resolve(val);
        };

        const finishReject = (err, offlineHint = false) => {
            if (settled) return;
            settled = true;
            cleanup();
            const wrapped = err instanceof Error ? err : new Error(`${err}`);
            wrapped.isDaemonOffline = offlineHint || isDaemonOfflineError(err);
            reject(wrapped);
        };

        const closeAsyncSafe = conn => {
            if (!conn) return;
            try {
                conn.close_async(GLib.PRIORITY_DEFAULT, null, (_c, closeRes) => {
                    try { _c.close_finish(closeRes); } catch (_) {}
                });
            } catch (_) {}
        };

        timeoutId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, timeoutSec, () => {
            timeoutId = 0;
            reqCancel.cancel();
            finishReject(new Error(`Pocketd 通信超时 (${timeoutSec}s)`), false);
            return GLib.SOURCE_REMOVE;
        });

        client.connect_async(address, reqCancel, (_client, res) => {
            let conn;
            try {
                conn = _client.connect_finish(res);
            } catch (e) {
                finishReject(e, isDaemonOfflineError(e));
                return;
            }

            if (settled || reqCancel.is_cancelled()) {
                closeAsyncSafe(conn);
                finishReject(new Error('request cancelled'), false);
                return;
            }

            const bytes = new TextEncoder().encode(`${JSON.stringify(payload)}\n`);
            const out = conn.get_output_stream();

            out.write_all_async(bytes, GLib.PRIORITY_DEFAULT, reqCancel, (outStream, writeRes) => {
                try {
                    outStream.write_all_finish(writeRes);
                } catch (err) {
                    closeAsyncSafe(conn);
                    finishReject(err, false);
                    return;
                }

                const dataIn = new Gio.DataInputStream({
                    base_stream: conn.get_input_stream(),
                });

                dataIn.read_line_async(GLib.PRIORITY_DEFAULT, reqCancel, (inStream, readRes) => {
                    try {
                        const [line] = inStream.read_line_finish_utf8(readRes);
                        closeAsyncSafe(conn);
                        if (!line) {
                            finishReject(new Error('Pocketd 返回空响应'), false);
                            return;
                        }
                        finishResolve(JSON.parse(line));
                    } catch (err) {
                        closeAsyncSafe(conn);
                        finishReject(err, false);
                    }
                });
            });
        });
    });
}

function detectTerminalBinary() {
    const candidates = [];

    const envTerm = (GLib.getenv('TERMINAL') || '').trim();
    if (envTerm) {
        const firstTok = envTerm.split(/\s+/)[0];
        if (firstTok) candidates.push(firstTok);
    }

    try {
        const schemaSource = Gio.SettingsSchemaSource.get_default();
        if (schemaSource && schemaSource.lookup('org.gnome.desktop.default-applications.terminal', true)) {
            const settings = new Gio.Settings({schema_id: 'org.gnome.desktop.default-applications.terminal'});
            const gExec = (settings.get_string('exec') || '').trim();
            if (gExec) candidates.push(gExec);
        }
    } catch (_) {}

    candidates.push(
        'ptyxis',
        'kgx',
        'gnome-terminal',
        'kitty',
        'alacritty',
        'wezterm',
        'ghostty',
        'konsole',
        'x-terminal-emulator',
    );

    const seen = new Set();
    for (const candidate of candidates) {
        if (!candidate || seen.has(candidate)) continue;
        seen.add(candidate);
        const resolved = GLib.find_program_in_path(candidate);
        if (resolved) {
            return {
                bin: resolved,
                base: GLib.path_get_basename(resolved),
            };
        }
    }
    return null;
}

function buildTerminalArgv(termInfo, title, logPath) {
    const tailArgs = ['tail', '-n', '200', '-f', '--', logPath];
    switch (termInfo.base) {
    case 'ptyxis':
    case 'kgx':
    case 'gnome-terminal':
        return [termInfo.bin, '--title', title, '--', ...tailArgs];
    case 'kitty':
        return [termInfo.bin, '--title', title, ...tailArgs];
    case 'alacritty':
        return [termInfo.bin, '-T', title, '-e', ...tailArgs];
    case 'wezterm':
        return [termInfo.bin, 'start', '--', ...tailArgs];
    case 'ghostty':
        return [termInfo.bin, `--title=${title}`, '-e', ...tailArgs];
    case 'konsole':
        return [termInfo.bin, '-p', `tabtitle=${title}`, '-e', ...tailArgs];
    default:
        return [termInfo.bin, '-e', ...tailArgs];
    }
}

function openLogsTerminal(svc) {
    const termInfo = detectTerminalBinary();
    if (!termInfo) {
        return {
            ok: false,
            error: '未找到可用终端，请安装终端或设置 TERMINAL 环境变量',
        };
    }

    const title = `Pocketd: ${svc.name || svc.cmd || `#${svc.id}`}`;
    const argv = buildTerminalArgv(termInfo, title, svc.log_path);
    try {
        Gio.Subprocess.new(argv, Gio.SubprocessFlags.NONE);
        return {ok: true};
    } catch (e) {
        logError(e, 'Pocketd: failed to launch log terminal');
        return {
            ok: false,
            error: `无法启动终端 (${termInfo.base}): ${e.message || e}`,
        };
    }
}

function traceSmoothCurve(cr, pts, minY, maxY) {
    if (pts.length === 0) return;
    cr.moveTo(pts[0].x, pts[0].y);
    if (pts.length === 1) return;
    if (pts.length === 2) {
        cr.lineTo(pts[1].x, pts[1].y);
        return;
    }

    const clampY = y => Math.max(minY, Math.min(maxY, y));
    for (let i = 0; i < pts.length - 1; i++) {
        const p0 = pts[Math.max(0, i - 1)];
        const p1 = pts[i];
        const p2 = pts[i + 1];
        const p3 = pts[Math.min(pts.length - 1, i + 2)];

        const cp1x = p1.x + (p2.x - p0.x) / 6;
        const cp1y = clampY(p1.y + (p2.y - p0.y) / 6);
        const cp2x = p2.x - (p3.x - p1.x) / 6;
        const cp2y = clampY(p2.y - (p3.y - p1.y) / 6);
        cr.curveTo(cp1x, cp1y, cp2x, cp2y, p2.x, p2.y);
    }
}

function drawMiniSparkline(cr, values, maxVal, w, h, rgb, inactive) {
    const padTop = 2;
    const padBottom = 2;
    const padX = 2;
    const usableH = Math.max(1, h - padTop - padBottom);
    const usableW = Math.max(1, w - padX * 2);
    const baseY = h - padBottom;

    cr.setSourceRGBA(1, 1, 1, 0.10);
    cr.setLineWidth(1);
    cr.moveTo(0, baseY + 0.5);
    cr.lineTo(w, baseY + 0.5);
    cr.stroke();

    if (!values || values.length === 0) return;

    const allZero = inactive || values.every(v => !v || v <= 0);
    if (allZero) return;

    const safeMax = Math.max(1, maxVal || 1);
    const toY = v => {
        if (!v || v <= 0) return baseY;
        const norm = Math.max(0, Math.min(1, v / safeMax));
        const px = Math.max(1.5, norm * usableH);
        return baseY - px;
    };

    let pts;
    if (values.length === 1) {
        const y = toY(values[0]);
        pts = [
            {x: padX, y},
            {x: w - padX, y},
        ];
    } else {
        const step = usableW / (values.length - 1);
        pts = values.map((v, i) => ({
            x: padX + i * step,
            y: toY(v),
        }));
    }

    cr.save();
    traceSmoothCurve(cr, pts, padTop, baseY);
    cr.lineTo(pts[pts.length - 1].x, baseY);
    cr.lineTo(pts[0].x, baseY);
    cr.closePath();

    const grad = new Cairo.LinearGradient(0, padTop, 0, baseY);
    grad.addColorStopRGBA(0, rgb[0], rgb[1], rgb[2], 0.22);
    grad.addColorStopRGBA(1, rgb[0], rgb[1], rgb[2], 0.02);
    cr.setSource(grad);
    cr.fill();
    cr.restore();

    cr.save();
    traceSmoothCurve(cr, pts, padTop, baseY);
    cr.setSourceRGBA(rgb[0], rgb[1], rgb[2], 0.92);
    cr.setLineWidth(1.5);
    cr.setLineCap(Cairo.LineCap.ROUND);
    cr.setLineJoin(Cairo.LineJoin.ROUND);
    cr.stroke();

    const last = pts[pts.length - 1];
    cr.setSourceRGBA(rgb[0], rgb[1], rgb[2], 1.0);
    cr.arc(last.x, last.y, 1.8, 0, Math.PI * 2);
    cr.fill();
    cr.restore();
}

const PocketdIndicator = GObject.registerClass(
class PocketdIndicator extends PanelMenu.Button {
    _init(extensionPath) {
        super._init(0.5, 'Pocketd');

        this._extensionPath = extensionPath || '';
        const iconPath = this._extensionPath ? `${this._extensionPath}/icons/pocketd-symbolic.svg` : '';
        const iconFile = iconPath ? Gio.File.new_for_path(iconPath) : null;
        this._brandIcon = (iconFile && iconFile.query_exists(null))
            ? new Gio.FileIcon({file: iconFile})
            : null;

        this._destroyed = false;
        this._cancellable = new Gio.Cancellable();
        this._pollTimeoutId = 0;
        this._monitorDebounceId = 0;
        this._stopAllConfirmTimerId = 0;
        this._stopAllConfirmArmed = false;
        this._stopAllBusy = false;
        this._cleanBusy = false;
        this._errorBannerTimerId = 0;
        this._errorBannerKind = null; // null | 'connection' | 'action'

        this._inFlight = false;
        this._pendingRefresh = null; // null | false | true
        this._lastData = null;
        this._lastRunningCount = 0;
        this._prevStatusById = new Map(); // svc.id -> status
        this._history = new Map(); // svc.id -> [{cpu, gpu, ram, vram}]
        this._rowMap = new Map(); // svc.id -> row controller
        this._emptyBox = null;

        this._dirMonitor = null;
        this._dirMonitorChangedId = 0;
        this._parentMonitor = null;
        this._parentMonitorChangedId = 0;

        // Taskbar button layout: icon + overlaid corner badge
        this._panelBox = new St.Widget({
            style_class: 'pocketd-panel-box',
            layout_manager: new Clutter.BinLayout(),
            y_align: Clutter.ActorAlign.CENTER,
        });

        this._panelIcon = new St.Icon({
            ...(this._brandIcon ? {gicon: this._brandIcon} : {icon_name: 'utilities-terminal-symbolic'}),
            style_class: 'system-status-icon pocketd-panel-icon',
            x_align: Clutter.ActorAlign.CENTER,
            y_align: Clutter.ActorAlign.CENTER,
            x_expand: true,
            y_expand: true,
        });

        this._panelBadge = new St.Label({
            text: '',
            style_class: 'pocketd-panel-badge',
            x_align: Clutter.ActorAlign.END,
            y_align: Clutter.ActorAlign.END,
            x_expand: true,
            y_expand: true,
            visible: false,
        });

        this._panelBox.add_child(this._panelIcon);
        this._panelBox.add_child(this._panelBadge);
        this.add_child(this._panelBox);

        // Borderless custom popup menu container
        const menuItem = new PopupMenu.PopupBaseMenuItem({
            reactive: false,
            can_focus: false,
            style_class: 'pocketd-menu-item',
        });

        this._container = new St.BoxLayout({
            vertical: true,
            style_class: 'pocketd-popup-container',
            x_expand: true,
        });

        // Header
        const header = new St.BoxLayout({
            style_class: 'pocketd-header',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });

        const titleBox = new St.BoxLayout({
            style_class: 'pocketd-title-box',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });

        const title = new St.Label({
            text: 'Pocketd',
            style_class: 'pocketd-title',
            y_align: Clutter.ActorAlign.CENTER,
        });

        this._countLabel = new St.Label({
            text: '',
            style_class: 'pocketd-subtitle-count',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });

        this._crashedLabel = new St.Label({
            text: '',
            style_class: 'pocketd-subtitle-crashed',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });

        titleBox.add_child(title);
        titleBox.add_child(this._countLabel);
        titleBox.add_child(this._crashedLabel);

        this._cleanBtn = new St.Button({
            label: '清理',
            style_class: 'pocketd-clean-btn',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });
        this._cleanBtn.connect('clicked', () => {
            this._handleCleanClick();
        });

        this._headerSep = new St.Widget({
            style_class: 'pocketd-header-sep',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });

        this._stopAllBtn = new St.Button({
            label: '全部停止',
            style_class: 'pocketd-stop-all-btn',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });
        this._stopAllBtn.connect('clicked', () => {
            this._handleStopAllClick();
        });

        header.add_child(titleBox);
        header.add_child(this._cleanBtn);
        header.add_child(this._headerSep);
        header.add_child(this._stopAllBtn);
        this._container.add_child(header);

        // Inline error / warning banner (for timeouts, terminal missing, action errors)
        this._errorBanner = new St.Label({
            text: '',
            style_class: 'pocketd-error-banner',
            x_expand: true,
            visible: false,
        });
        this._errorBanner.clutter_text.line_wrap = true;
        this._container.add_child(this._errorBanner);

        // Scrollable service list
        this._scrollView = new St.ScrollView({
            style_class: 'pocketd-scroll',
            hscrollbar_policy: St.PolicyType.NEVER,
            vscrollbar_policy: St.PolicyType.AUTOMATIC,
            overlay_scrollbars: true,
            x_expand: true,
        });

        this._listBox = new St.BoxLayout({
            vertical: true,
            style_class: 'pocketd-list',
            x_expand: true,
        });
        this._scrollView.set_child(this._listBox);
        this._container.add_child(this._scrollView);

        menuItem.add_child(this._container);
        this.menu.addMenuItem(menuItem);

        // Poll metrics ONLY while popup menu is open (0Hz when closed)
        this._menuOpenId = this.menu.connect('open-state-changed', (_menu, isOpen) => {
            if (this._destroyed) return;
            if (isOpen) {
                this._startOpenPolling();
                this._refresh(true);
            } else {
                this._stopOpenPolling();
                this._disarmStopAllConfirm();
                for (const ctrl of this._rowMap.values()) {
                    this._disarmRemoveConfirm(ctrl);
                }
            }
        });

        // Initial render + 0Hz FileMonitor setup + single lightweight status check
        this._showEmptyState();
        this._setupFileMonitors();
        this._refresh(false);
    }

    _showErrorBanner(msg, {kind = 'action', autoHideMs = 5000} = {}) {
        if (this._destroyed) return;
        this._clearErrorBannerTimer();
        this._errorBannerKind = kind;
        this._errorBanner.text = msg;
        this._errorBanner.visible = true;
        if (autoHideMs > 0) {
            this._errorBannerTimerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, autoHideMs, () => {
                this._errorBannerTimerId = 0;
                if (!this._destroyed) {
                    this._errorBanner.visible = false;
                    this._errorBannerKind = null;
                }
                return GLib.SOURCE_REMOVE;
            });
        }
    }

    _hideErrorBanner(kind = null) {
        if (kind !== null && this._errorBannerKind !== kind) return;
        this._clearErrorBannerTimer();
        this._errorBannerKind = null;
        if (!this._destroyed && this._errorBanner) {
            this._errorBanner.visible = false;
        }
    }

    _clearErrorBannerTimer() {
        if (this._errorBannerTimerId) {
            GLib.source_remove(this._errorBannerTimerId);
            this._errorBannerTimerId = 0;
        }
    }

    _startOpenPolling() {
        this._stopOpenPolling();
        if (this._destroyed) return;
        this._pollTimeoutId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, OPEN_POLL_MS, () => {
            if (this._destroyed || !this.menu.isOpen) {
                this._pollTimeoutId = 0;
                return GLib.SOURCE_REMOVE;
            }
            this._refresh(true);
            return GLib.SOURCE_CONTINUE;
        });
    }

    _stopOpenPolling() {
        if (this._pollTimeoutId) {
            GLib.source_remove(this._pollTimeoutId);
            this._pollTimeoutId = 0;
        }
    }

    _teardownFileMonitors() {
        if (this._monitorDebounceId) {
            GLib.source_remove(this._monitorDebounceId);
            this._monitorDebounceId = 0;
        }
        if (this._dirMonitor) {
            if (this._dirMonitorChangedId) {
                this._dirMonitor.disconnect(this._dirMonitorChangedId);
                this._dirMonitorChangedId = 0;
            }
            this._dirMonitor.cancel();
            this._dirMonitor = null;
        }
        if (this._parentMonitor) {
            if (this._parentMonitorChangedId) {
                this._parentMonitor.disconnect(this._parentMonitorChangedId);
                this._parentMonitorChangedId = 0;
            }
            this._parentMonitor.cancel();
            this._parentMonitor = null;
        }
    }

    _setupFileMonitors() {
        this._teardownFileMonitors();
        if (this._destroyed) return;

        const pocketdDirPath = getRuntimeDir();
        const dirFile = Gio.File.new_for_path(pocketdDirPath);

        if (dirFile.query_exists(null)) {
            this._watchPocketdDir(dirFile);
        } else {
            this._watchParentDir(dirFile);
        }
    }

    _watchPocketdDir(dirFile) {
        try {
            this._dirMonitor = dirFile.monitor_directory(Gio.FileMonitorFlags.NONE, this._cancellable);
            this._dirMonitorChangedId = this._dirMonitor.connect('changed', (_mon, file, _other, eventType) => {
                if (this._destroyed) return;
                const base = file ? file.get_basename() : '';
                if (eventType === Gio.FileMonitorEvent.DELETED && (!base || base === dirFile.get_basename())) {
                    this._setupFileMonitors();
                    this._scheduleMonitorRefresh();
                    return;
                }
                if (base === 'state.rev' || base === 'pocketd.sock') {
                    this._scheduleMonitorRefresh();
                }
            });
        } catch (e) {
            logError(e, 'Pocketd: failed to monitor runtime directory');
        }
    }

    _watchParentDir(dirFile) {
        const parent = dirFile.get_parent();
        const targetBase = dirFile.get_basename();
        if (!parent) return;

        try {
            this._parentMonitor = parent.monitor_directory(Gio.FileMonitorFlags.NONE, this._cancellable);
            this._parentMonitorChangedId = this._parentMonitor.connect('changed', (_mon, file, _other, eventType) => {
                if (this._destroyed) return;
                const base = file ? file.get_basename() : '';
                if (base === targetBase && (
                    eventType === Gio.FileMonitorEvent.CREATED ||
                    eventType === Gio.FileMonitorEvent.CHANGES_DONE_HINT
                )) {
                    this._setupFileMonitors();
                    this._scheduleMonitorRefresh();
                }
            });
        } catch (e) {
            logError(e, 'Pocketd: failed to monitor parent runtime directory');
        }
    }

    _scheduleMonitorRefresh() {
        if (this._destroyed) return;
        if (this._monitorDebounceId) {
            GLib.source_remove(this._monitorDebounceId);
            this._monitorDebounceId = 0;
        }
        this._monitorDebounceId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, MONITOR_DEBOUNCE_MS, () => {
            this._monitorDebounceId = 0;
            if (!this._destroyed) {
                this._refresh(this.menu.isOpen);
            }
            return GLib.SOURCE_REMOVE;
        });
    }

    _recordHistory(services) {
        const liveIds = new Set();
        for (const svc of services) {
            liveIds.add(svc.id);
            if (svc.status !== 'running') continue;

            let arr = this._history.get(svc.id);
            if (!arr) {
                arr = [];
                this._history.set(svc.id, arr);
            }
            arr.push({
                cpu: Math.max(0, Number(svc.cpu_pct) || 0),
                gpu: Math.max(0, Number(svc.gpu_pct) || 0),
                ram: Math.max(0, Number(svc.ram_mb) || 0),
                vram: Math.max(0, Number(svc.vram_mb) || 0),
            });
            if (arr.length > MAX_HISTORY_POINTS) {
                arr.shift();
            }
        }
        for (const id of Array.from(this._history.keys())) {
            if (!liveIds.has(id)) {
                this._history.delete(id);
            }
        }
    }

    _checkCrashNotifications(services) {
        const currentIds = new Set();
        for (const svc of services) {
            currentIds.add(svc.id);
            const prevStatus = this._prevStatusById.get(svc.id);
            if (prevStatus === 'running' && svc.status === 'crashed') {
                const detail = svc.last_error
                    ? `#${svc.id} ${svc.name}: ${svc.last_error}`
                    : `#${svc.id} ${svc.name} (exit ${svc.exit_code ?? '?'})`;
                try {
                    Main.notify('Pocketd 服务异常退出', detail);
                } catch (e) {
                    logError(e, 'Pocketd: Main.notify failed');
                }
            }
            this._prevStatusById.set(svc.id, svc.status);
        }
        for (const id of Array.from(this._prevStatusById.keys())) {
            if (!currentIds.has(id)) {
                this._prevStatusById.delete(id);
            }
        }
    }

    _disarmStopAllConfirm() {
        if (this._stopAllConfirmTimerId) {
            GLib.source_remove(this._stopAllConfirmTimerId);
            this._stopAllConfirmTimerId = 0;
        }
        this._stopAllConfirmArmed = false;
        if (!this._destroyed && this._stopAllBtn && !this._stopAllBusy) {
            this._stopAllBtn.label = '全部停止';
            this._stopAllBtn.remove_style_class_name('confirming');
        }
    }

    async _handleStopAllClick() {
        if (this._destroyed || this._stopAllBusy) return;
        if (!this._stopAllConfirmArmed) {
            this._stopAllConfirmArmed = true;
            this._stopAllBtn.label = '确认停止?';
            this._stopAllBtn.add_style_class_name('confirming');
            this._stopAllConfirmTimerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, CONFIRM_TIMEOUT_MS, () => {
                this._stopAllConfirmTimerId = 0;
                this._disarmStopAllConfirm();
                return GLib.SOURCE_REMOVE;
            });
            return;
        }

        this._disarmStopAllConfirm();
        this._stopAllBusy = true;
        this._stopAllBtn.reactive = false;
        this._stopAllBtn.label = '停止中…';
        try {
            const resp = await sendSocketRequest(
                {cmd: 'stop_all'},
                {timeoutSec: ACTION_TIMEOUT_SEC, cancellable: this._cancellable},
            );
            if (!this._destroyed && resp && resp.ok === false) {
                this._showErrorBanner(resp.error || '全部停止失败');
            }
        } catch (e) {
            if (!this._destroyed) {
                this._showErrorBanner(`全部停止失败: ${e.message || e}`);
            }
        } finally {
            this._stopAllBusy = false;
            if (!this._destroyed) {
                this._stopAllBtn.reactive = true;
                this._stopAllBtn.label = '全部停止';
                this._refresh(this.menu.isOpen);
            }
        }
    }

    async _handleCleanClick() {
        if (this._destroyed || this._cleanBusy) return;
        this._cleanBusy = true;
        this._cleanBtn.reactive = false;
        this._cleanBtn.label = '清理中…';
        try {
            const resp = await sendSocketRequest(
                {cmd: 'clean'},
                {timeoutSec: ACTION_TIMEOUT_SEC, cancellable: this._cancellable},
            );
            if (!this._destroyed && resp && resp.ok === false) {
                this._showErrorBanner(resp.error || '清理失败');
            }
        } catch (e) {
            if (!this._destroyed) {
                this._showErrorBanner(`清理失败: ${e.message || e}`);
            }
        } finally {
            this._cleanBusy = false;
            if (!this._destroyed) {
                this._cleanBtn.reactive = true;
                this._refresh(this.menu.isOpen);
            }
        }
    }

    async _runRowAction(ctrl, payload, pendingLabel) {
        if (this._destroyed || ctrl.pendingAction) return;
        this._disarmRemoveConfirm(ctrl);
        ctrl.pendingAction = pendingLabel;
        this._applyRowBusyState(ctrl, true);
        this._updateRowExtraDisplay(ctrl);

        try {
            const resp = await sendSocketRequest(
                payload,
                {timeoutSec: ACTION_TIMEOUT_SEC, cancellable: this._cancellable},
            );
            if (!this._destroyed && resp && resp.ok === false) {
                this._showErrorBanner(resp.error || '操作失败');
            }
        } catch (e) {
            if (!this._destroyed) {
                this._showErrorBanner(`操作失败: ${e.message || e}`);
            }
        } finally {
            if (!this._destroyed) {
                ctrl.pendingAction = null;
                if (this._rowMap.get(ctrl.id) === ctrl) {
                    this._applyRowBusyState(ctrl, false);
                    this._updateRowExtraDisplay(ctrl);
                }
                this._refresh(this.menu.isOpen);
            }
        }
    }

    _applyRowBusyState(ctrl, busy) {
        const btns = [
            ctrl.logsBtn,
            ctrl.restartBtn,
            ctrl.toggleBtn,
            ctrl.removeBtn,
            ctrl.removeConfirmBtn,
        ];
        for (const b of btns) {
            if (!b) continue;
            b.reactive = !busy;
            if (busy) {
                b.add_style_class_name('busy');
            } else {
                b.remove_style_class_name('busy');
            }
        }
    }

    async _refresh(withMetrics) {
        if (this._destroyed) return;
        if (this._inFlight) {
            this._pendingRefresh = this._pendingRefresh === true || withMetrics;
            return;
        }
        this._inFlight = true;
        let data = null;

        try {
            data = await sendSocketRequest(
                {cmd: 'list', metrics: Boolean(withMetrics)},
                {timeoutSec: LIST_TIMEOUT_SEC, cancellable: this._cancellable},
            );
        } catch (err) {
            this._inFlight = false;
            if (this._destroyed) return;

            if (err && err.isDaemonOffline) {
                // Daemon genuinely not running: reset state cleanly
                this._lastData = null;
                this._lastRunningCount = 0;
                this._prevStatusById.clear();
                this._history.clear();
                this._hideErrorBanner('connection');
                this._updateBadge(0, 0);
                this._countLabel.visible = false;
                this._crashedLabel.visible = false;
                this._headerSep.visible = false;
                this._cleanBtn.visible = false;
                this._stopAllBtn.visible = false;
                this._showEmptyState();
            } else if (this.menu.isOpen) {
                // Timeout or transient error: preserve existing list & history, show inline banner
                this._showErrorBanner(`连接异常: ${err.message || err}`, {
                    kind: 'connection',
                    autoHideMs: 6000,
                });
            }
            this._flushPendingRefresh();
            return;
        }

        if (this._destroyed) {
            this._inFlight = false;
            return;
        }

        try {
            this._hideErrorBanner('connection');
            const services = Array.isArray(data.services) ? data.services : [];
            const running = data.running_count || 0;
            const crashed = data.crashed_count || 0;
            this._lastData = data;
            this._lastRunningCount = running;

            this._checkCrashNotifications(services);
            if (withMetrics) {
                this._recordHistory(services);
            }
            this._updateBadge(running, crashed);
            if (this.menu.isOpen) {
                this._renderPopup(data);
            }
        } catch (err) {
            logError(err, 'Pocketd: failed to render popup');
        } finally {
            this._inFlight = false;
            this._flushPendingRefresh();
        }
    }

    _flushPendingRefresh() {
        if (this._destroyed || this._pendingRefresh === null) return;
        const nextWithMetrics = this._pendingRefresh;
        this._pendingRefresh = null;
        this._refresh(nextWithMetrics);
    }

    _updateBadge(running, crashed) {
        if (this._destroyed) return;
        this._panelBadge.remove_style_class_name('running');
        this._panelBadge.remove_style_class_name('crashed');
        if (crashed > 0) {
            this._panelBadge.text = `!${crashed}`;
            this._panelBadge.add_style_class_name('crashed');
            this._panelBadge.visible = true;
        } else if (running > 0) {
            this._panelBadge.text = `${running}`;
            this._panelBadge.add_style_class_name('running');
            this._panelBadge.visible = true;
        } else {
            this._panelBadge.text = '';
            this._panelBadge.visible = false;
        }
    }

    _clearAllRows() {
        for (const ctrl of this._rowMap.values()) {
            this._disarmRemoveConfirm(ctrl);
            if (ctrl.row.get_parent() === this._listBox) {
                this._listBox.remove_child(ctrl.row);
            }
            ctrl.row.destroy();
        }
        this._rowMap.clear();
    }

    _showEmptyState() {
        this._clearAllRows();
        if (this._emptyBox) return;

        const box = new St.BoxLayout({
            vertical: true,
            style_class: 'pocketd-empty-box',
            x_expand: true,
        });

        const emptyIcon = new St.Icon({
            ...(this._brandIcon ? {gicon: this._brandIcon} : {icon_name: 'utilities-terminal-symbolic'}),
            style_class: 'pocketd-empty-icon',
            x_align: Clutter.ActorAlign.CENTER,
        });

        const emptyTitle = new St.Label({
            text: '暂无托管服务',
            style_class: 'pocketd-empty-title',
            x_expand: true,
        });

        const emptyHint = new St.Label({
            text: '终端命令前加 pk 启动，如 pk npm run dev',
            style_class: 'pocketd-empty-hint',
            x_expand: true,
        });

        box.add_child(emptyIcon);
        box.add_child(emptyTitle);
        box.add_child(emptyHint);
        this._emptyBox = box;
        this._listBox.add_child(box);
    }

    _hideEmptyState() {
        if (!this._emptyBox) return;
        if (this._emptyBox.get_parent() === this._listBox) {
            this._listBox.remove_child(this._emptyBox);
        }
        this._emptyBox.destroy();
        this._emptyBox = null;
    }

    _renderPopup(data) {
        const services = Array.isArray(data.services) ? data.services : [];
        const running = data.running_count || 0;
        const crashed = data.crashed_count || 0;
        const cleanableCount = services.filter(s => s.status === 'stopped' || s.status === 'exited').length;

        if (services.length > 0) {
            this._countLabel.text = running > 0 ? `${running} 运行` : `0/${services.length} 运行`;
            this._countLabel.visible = true;
        } else {
            this._countLabel.visible = false;
        }

        if (crashed > 0) {
            this._crashedLabel.text = `· ${crashed} 异常`;
            this._crashedLabel.visible = true;
        } else {
            this._crashedLabel.visible = false;
        }

        const gpuState = data.gpu_state || 'unavailable';

        this._cleanBtn.visible = cleanableCount > 0;
        if (!this._cleanBusy && cleanableCount > 0) {
            this._cleanBtn.label = `清理 ${cleanableCount}`;
        }
        this._stopAllBtn.visible = running >= 2;
        if (running < 2) {
            this._disarmStopAllConfirm();
        }
        this._headerSep.visible = cleanableCount > 0 && running >= 2;

        if (services.length === 0) {
            this._showEmptyState();
            return;
        }

        this._hideEmptyState();

        // Shared VRAM Y-scale using real backend total_vram_mb when available
        let maxVramSeen = 0;
        for (const svc of services) {
            const arr = this._history.get(svc.id);
            if (arr) {
                for (const pt of arr) {
                    if (pt.vram > maxVramSeen) maxVramSeen = pt.vram;
                }
            }
            if ((svc.vram_mb || 0) > maxVramSeen) {
                maxVramSeen = svc.vram_mb;
            }
        }
        const sharedVramScale = (data.total_vram_mb && data.total_vram_mb > 0)
            ? data.total_vram_mb
            : Math.max(4096, maxVramSeen * 1.25);

        // Incremental reconciliation by service ID (preserves scroll, hover & click stability)
        const nextIds = new Set(services.map(s => s.id));
        for (const [id, ctrl] of Array.from(this._rowMap.entries())) {
            if (!nextIds.has(id)) {
                this._disarmRemoveConfirm(ctrl);
                if (ctrl.row.get_parent() === this._listBox) {
                    this._listBox.remove_child(ctrl.row);
                }
                ctrl.row.destroy();
                this._rowMap.delete(id);
            }
        }

        for (let i = 0; i < services.length; i++) {
            const svc = services[i];
            let ctrl = this._rowMap.get(svc.id);
            if (!ctrl) {
                ctrl = this._createServiceRow(svc);
                this._rowMap.set(svc.id, ctrl);
                this._listBox.insert_child_at_index(ctrl.row, i);
            } else if (this._listBox.get_child_at_index(i) !== ctrl.row) {
                this._listBox.set_child_at_index(ctrl.row, i);
            }
            this._updateServiceRow(ctrl, svc, gpuState, sharedVramScale);
        }
    }

    _disarmRemoveConfirm(ctrl) {
        if (ctrl.removeConfirmTimerId) {
            GLib.source_remove(ctrl.removeConfirmTimerId);
            ctrl.removeConfirmTimerId = 0;
        }
        if (ctrl.removeConfirmArmed) {
            ctrl.removeConfirmArmed = false;
            if (!this._destroyed) {
                if (ctrl.removeConfirmBtn) ctrl.removeConfirmBtn.visible = false;
                if (ctrl.removeBtn) ctrl.removeBtn.visible = true;
            }
        }
    }

    _updateRowExtraDisplay(ctrl) {
        if (this._destroyed || !ctrl || !ctrl.extraLbl) return;
        const isCrashed = ctrl.svc && ctrl.svc.status === 'crashed';
        ctrl.extraLbl.remove_style_class_name('crashed');
        ctrl.extraLbl.remove_style_class_name('exited');
        ctrl.extraLbl.remove_style_class_name('pending');

        if (ctrl.pendingAction) {
            ctrl.extraLbl.text = ctrl.pendingAction;
            ctrl.extraLbl.add_style_class_name('pending');
        } else {
            ctrl.extraLbl.text = ctrl.defaultExtraText || '';
            if (isCrashed) {
                ctrl.extraLbl.add_style_class_name('crashed');
            } else if (ctrl.svc && ctrl.svc.status === 'exited') {
                ctrl.extraLbl.add_style_class_name('exited');
            }
        }
    }

    _createServiceRow(svc) {
        const ctrl = {
            id: svc.id,
            svc,
            defaultExtraText: '',
            pendingAction: null,
            removeConfirmArmed: false,
            removeConfirmTimerId: 0,
            portsExpanded: false,
            lastPortsKey: '',
            lastStatus: null,
            lastGpuState: 'unavailable',
            lastSharedVramScale: 4096,
        };

        const card = new St.BoxLayout({
            style_class: 'pocketd-card stopped',
            x_expand: true,
        });

        const statusRail = new St.Widget({
            style_class: 'pocketd-status-rail stopped',
            y_expand: true,
        });

        const content = new St.BoxLayout({
            vertical: true,
            style_class: 'pocketd-card-content',
            x_expand: true,
        });

        const topRow = new St.BoxLayout({
            style_class: 'pocketd-body-top',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });

        const idBadge = new St.Label({
            text: `#${svc.id}`,
            style_class: 'pocketd-row-id',
            y_align: Clutter.ActorAlign.CENTER,
        });

        const titleLbl = new St.Label({
            text: '',
            style_class: 'pocketd-svc-title',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });
        titleLbl.clutter_text.ellipsize = Pango.EllipsizeMode.END;

        const actions = new St.BoxLayout({
            style_class: 'pocketd-actions',
            y_align: Clutter.ActorAlign.CENTER,
        });

        const logsBtn = this._makeRowIconButton(
            'utilities-terminal-symbolic',
            '查看实时日志',
            '',
            () => {
                const res = openLogsTerminal(ctrl.svc);
                if (!res.ok) {
                    this._showErrorBanner(res.error);
                } else {
                    this.menu.close();
                }
            },
        );

        const restartBtn = this._makeRowIconButton(
            'view-refresh-symbolic',
            '重启服务',
            '',
            () => this._runRowAction(ctrl, {cmd: 'restart', target: `${ctrl.id}`}, '重启中…'),
        );

        const toggleBtn = this._makeRowIconButton(
            'media-playback-stop-symbolic',
            '停止服务（保留记录）',
            'danger',
            () => {
                if (ctrl.svc.status === 'running') {
                    this._runRowAction(ctrl, {cmd: 'stop', target: `${ctrl.id}`}, '停止中…');
                } else {
                    this._runRowAction(ctrl, {cmd: 'resume', target: `${ctrl.id}`}, '启动中…');
                }
            },
        );

        const actionSep = new St.Widget({
            style_class: 'pocketd-action-sep',
            y_align: Clutter.ActorAlign.CENTER,
        });

        const removeBtn = this._makeRowIconButton(
            'user-trash-symbolic',
            '移除服务并删除日志',
            'remove',
            () => {
                if (ctrl.pendingAction || ctrl.removeConfirmArmed) return;
                ctrl.removeConfirmArmed = true;
                removeBtn.visible = false;
                removeConfirmBtn.visible = true;
                ctrl.removeConfirmTimerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, CONFIRM_TIMEOUT_MS, () => {
                    ctrl.removeConfirmTimerId = 0;
                    this._disarmRemoveConfirm(ctrl);
                    return GLib.SOURCE_REMOVE;
                });
            },
        );

        const removeConfirmBtn = new St.Button({
            label: '确认删?',
            style_class: 'pocketd-remove-confirm-btn',
            accessible_name: '确认移除服务并删除日志',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });
        removeConfirmBtn.connect('clicked', () => {
            if (ctrl.pendingAction) return;
            this._runRowAction(ctrl, {cmd: 'remove', target: `${ctrl.id}`}, '移除中…');
        });

        actions.add_child(logsBtn);
        actions.add_child(restartBtn);
        actions.add_child(toggleBtn);
        actions.add_child(actionSep);
        actions.add_child(removeBtn);
        actions.add_child(removeConfirmBtn);

        topRow.add_child(idBadge);
        topRow.add_child(titleLbl);
        topRow.add_child(actions);

        const metaRow = new St.BoxLayout({
            style_class: 'pocketd-meta-row',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });

        const extraLbl = new St.Label({
            text: '',
            style_class: 'pocketd-extra',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });
        extraLbl.clutter_text.ellipsize = Pango.EllipsizeMode.END;

        const inlinePortsBox = new St.BoxLayout({
            style_class: 'pocketd-ports-inline',
            y_align: Clutter.ActorAlign.CENTER,
            visible: false,
        });

        metaRow.add_child(extraLbl);
        metaRow.add_child(inlinePortsBox);

        const overflowPortsBox = new St.BoxLayout({
            style_class: 'pocketd-ports-overflow',
            vertical: true,
            x_expand: true,
            visible: false,
        });

        const errorInner = new St.BoxLayout({
            style_class: 'pocketd-error-box-inner',
            x_expand: true,
            x_align: Clutter.ActorAlign.FILL,
        });

        const errorLbl = new St.Label({
            text: '',
            style_class: 'pocketd-last-error',
            x_expand: true,
            y_align: Clutter.ActorAlign.START,
        });
        errorLbl.clutter_text.line_wrap = true;
        errorLbl.clutter_text.line_wrap_mode = Pango.WrapMode.WORD_CHAR;

        const errorHint = new St.Label({
            text: '日志 ↗',
            style_class: 'pocketd-error-hint',
            y_align: Clutter.ActorAlign.START,
        });

        errorInner.add_child(errorLbl);
        errorInner.add_child(errorHint);

        const errorBtn = new St.Button({
            style_class: 'pocketd-error-box',
            accessible_name: '查看完整日志',
            x_expand: true,
            x_align: Clutter.ActorAlign.FILL,
            visible: false,
            child: errorInner,
        });
        errorBtn.connect('clicked', () => {
            if (this._destroyed) return;
            const res = openLogsTerminal(ctrl.svc);
            if (!res.ok) {
                this._showErrorBanner(res.error);
            } else {
                this.menu.close();
            }
        });

        const chartsRow = new St.BoxLayout({
            style_class: 'pocketd-charts-row',
            x_expand: true,
            visible: false,
        });
        chartsRow.layout_manager.homogeneous = true;

        const cpuChart = this._createMiniMetricChart('CPU', [0.38, 0.65, 0.98]);
        const gpuChart = this._createMiniMetricChart('GPU', [0.20, 0.83, 0.60]);
        const ramChart = this._createMiniMetricChart('RAM', [0.65, 0.55, 0.98]);
        const vramChart = this._createMiniMetricChart('VRAM', [0.96, 0.62, 0.04]);

        chartsRow.add_child(cpuChart.col);
        chartsRow.add_child(gpuChart.col);
        chartsRow.add_child(ramChart.col);
        chartsRow.add_child(vramChart.col);

        content.add_child(topRow);
        content.add_child(metaRow);
        content.add_child(overflowPortsBox);
        content.add_child(errorBtn);
        content.add_child(chartsRow);

        card.add_child(statusRail);
        card.add_child(content);

        Object.assign(ctrl, {
            row: card,
            statusRail,
            content,
            idBadge,
            titleLbl,
            extraLbl,
            inlinePortsBox,
            overflowPortsBox,
            errorBtn,
            errorLbl,
            logsBtn,
            restartBtn,
            toggleBtn,
            removeBtn,
            removeConfirmBtn,
            chartsRow,
            charts: {
                cpu: cpuChart,
                gpu: gpuChart,
                ram: ramChart,
                vram: vramChart,
            },
        });
        return ctrl;
    }

    _updateServiceRow(ctrl, svc, gpuState, sharedVramScale) {
        ctrl.svc = svc;
        ctrl.lastGpuState = gpuState;
        ctrl.lastSharedVramScale = sharedVramScale;
        const isRunning = svc.status === 'running';
        const isCrashed = svc.status === 'crashed';
        const isExited = svc.status === 'exited';

        // Update card status style class (4 distinct states: running / crashed / exited / stopped)
        const nextStatus = isRunning ? 'running' : (isCrashed ? 'crashed' : (isExited ? 'exited' : 'stopped'));
        if (ctrl.lastStatus !== nextStatus) {
            for (const target of [ctrl.row, ctrl.statusRail, ctrl.idBadge]) {
                target.remove_style_class_name('running');
                target.remove_style_class_name('crashed');
                target.remove_style_class_name('exited');
                target.remove_style_class_name('stopped');
                target.add_style_class_name(nextStatus);
            }
            ctrl.lastStatus = nextStatus;

            // Update stop / start toggle button icon & style
            const icon = ctrl.toggleBtn.get_child();
            ctrl.toggleBtn.remove_style_class_name('danger');
            ctrl.toggleBtn.remove_style_class_name('start');
            if (isRunning) {
                icon.icon_name = 'media-playback-stop-symbolic';
                ctrl.toggleBtn.add_style_class_name('danger');
                ctrl.toggleBtn.accessible_name = '停止服务（保留记录）';
            } else {
                icon.icon_name = 'media-playback-start-symbolic';
                ctrl.toggleBtn.add_style_class_name('start');
                ctrl.toggleBtn.accessible_name = '重新启动服务';
            }
        }

        ctrl.restartBtn.visible = isRunning;
        if (isCrashed) {
            ctrl.logsBtn.add_style_class_name('crashed-logs');
        } else {
            ctrl.logsBtn.remove_style_class_name('crashed-logs');
        }
        if (!isRunning && !isCrashed) {
            ctrl.titleLbl.add_style_class_name('muted');
        } else {
            ctrl.titleLbl.remove_style_class_name('muted');
        }

        // Update title & secondary metadata
        ctrl.titleLbl.text = getCardTitle(svc);
        ctrl.defaultExtraText = formatExtraInfo(svc);
        this._updateRowExtraDisplay(ctrl);

        // Crashed clickable fault box
        if (isCrashed && svc.last_error) {
            const rawErr = `${svc.last_error}`.trim();
            ctrl.errorLbl.text = rawErr.length > 140 ? `${rawErr.slice(0, 140)}…` : rawErr;
            ctrl.errorBtn.visible = true;
        } else {
            ctrl.errorBtn.visible = false;
        }

        // Adaptive inline TCP port badges (collapse to +N only when overflowing inline budget)
        const rawPorts = isRunning && Array.isArray(svc.ports) ? svc.ports : [];
        const ports = Array.from(new Set(rawPorts.filter(p => Number.isInteger(p) && p > 0 && p <= 65535)))
            .sort((a, b) => a - b);

        let totalPortsW = 0;
        for (let i = 0; i < ports.length; i++) {
            totalPortsW += estimatePortChipWidth(ports[i]) + (i > 0 ? 4 : 0);
        }
        const fitsInline = totalPortsW <= INLINE_PORTS_BUDGET_PX;
        if (fitsInline) {
            ctrl.portsExpanded = false;
        }

        const portsKey = `${ports.join(',')}|${fitsInline ? 1 : 0}|${ctrl.portsExpanded ? 1 : 0}`;
        if (portsKey !== ctrl.lastPortsKey) {
            ctrl.lastPortsKey = portsKey;
            ctrl.inlinePortsBox.destroy_all_children();
            ctrl.overflowPortsBox.destroy_all_children();

            if (ports.length > 0) {
                const makePortBtn = (port) => {
                    const url = `http://localhost:${port}`;
                    const contentBox = new St.BoxLayout({
                        style_class: 'pocketd-port-badge-inner',
                        y_align: Clutter.ActorAlign.CENTER,
                    });
                    contentBox.add_child(new St.Label({
                        text: `:${port}`,
                        style_class: 'pocketd-port-text',
                        y_align: Clutter.ActorAlign.CENTER,
                    }));
                    contentBox.add_child(new St.Label({
                        text: '↗',
                        style_class: 'pocketd-port-arrow',
                        y_align: Clutter.ActorAlign.CENTER,
                    }));

                    const portBtn = new St.Button({
                        style_class: 'pocketd-port-badge',
                        accessible_name: `在浏览器打开 ${url}`,
                        track_hover: true,
                        y_align: Clutter.ActorAlign.CENTER,
                        child: contentBox,
                    });
                    portBtn.connect('clicked', () => {
                        if (this._destroyed) return;
                        try {
                            Gio.AppInfo.launch_default_for_uri(url, null);
                            this.menu.close();
                        } catch (e) {
                            this._showErrorBanner(`无法打开 ${url}: ${e.message || e}`);
                        }
                    });
                    return portBtn;
                };

                if (fitsInline) {
                    for (const port of ports) {
                        ctrl.inlinePortsBox.add_child(makePortBtn(port));
                    }
                    ctrl.inlinePortsBox.visible = true;
                    ctrl.overflowPortsBox.visible = false;
                } else if (!ctrl.portsExpanded) {
                    const budget = INLINE_PORTS_BUDGET_PX - 32;
                    let used = 0;
                    let fitCount = 0;
                    for (const port of ports) {
                        const chipW = estimatePortChipWidth(port) + (fitCount > 0 ? 4 : 0);
                        if (fitCount === 0 || used + chipW <= budget) {
                            used += chipW;
                            fitCount++;
                        } else {
                            break;
                        }
                    }

                    for (const port of ports.slice(0, fitCount)) {
                        ctrl.inlinePortsBox.add_child(makePortBtn(port));
                    }
                    const hiddenCount = ports.length - fitCount;
                    const moreBtn = new St.Button({
                        label: `+${hiddenCount}`,
                        style_class: 'pocketd-port-more',
                        accessible_name: `展开全部 ${ports.length} 个端口`,
                        track_hover: true,
                        y_align: Clutter.ActorAlign.CENTER,
                    });
                    moreBtn.connect('clicked', () => {
                        if (this._destroyed) return;
                        ctrl.portsExpanded = true;
                        ctrl.lastPortsKey = null;
                        this._updateServiceRow(ctrl, ctrl.svc, ctrl.lastGpuState, ctrl.lastSharedVramScale);
                    });
                    ctrl.inlinePortsBox.add_child(moreBtn);
                    ctrl.inlinePortsBox.visible = true;
                    ctrl.overflowPortsBox.visible = false;
                } else {
                    const collapseBtn = new St.Button({
                        label: '收起',
                        style_class: 'pocketd-port-more',
                        accessible_name: '收起多余端口',
                        track_hover: true,
                        y_align: Clutter.ActorAlign.CENTER,
                    });
                    collapseBtn.connect('clicked', () => {
                        if (this._destroyed) return;
                        ctrl.portsExpanded = false;
                        ctrl.lastPortsKey = null;
                        this._updateServiceRow(ctrl, ctrl.svc, ctrl.lastGpuState, ctrl.lastSharedVramScale);
                    });
                    ctrl.inlinePortsBox.add_child(collapseBtn);
                    ctrl.inlinePortsBox.visible = true;

                    const allChips = ports.map(makePortBtn);
                    for (let i = 0; i < allChips.length; i += EXPANDED_PORTS_PER_ROW) {
                        const line = new St.BoxLayout({
                            style_class: 'pocketd-ports-line',
                        });
                        for (const chip of allChips.slice(i, i + EXPANDED_PORTS_PER_ROW)) {
                            line.add_child(chip);
                        }
                        ctrl.overflowPortsBox.add_child(line);
                    }
                    ctrl.overflowPortsBox.visible = true;
                }
            } else {
                ctrl.inlinePortsBox.visible = false;
                ctrl.overflowPortsBox.visible = false;
            }
        }

        // Sparklines (4 metrics in one row; RAM & VRAM scaled to hardware totals)
        if (isRunning) {
            const history = (this._history.get(svc.id) || [{
                cpu: Math.max(0, Number(svc.cpu_pct) || 0),
                gpu: Math.max(0, Number(svc.gpu_pct) || 0),
                ram: Math.max(0, Number(svc.ram_mb) || 0),
                vram: Math.max(0, Number(svc.vram_mb) || 0),
            }]).slice();

            const cpuVals = history.map(p => p.cpu);
            const gpuVals = history.map(p => p.gpu);
            const ramVals = history.map(p => p.ram);
            const vramVals = history.map(p => p.vram);

            const cpuMax = Math.max(100, ...cpuVals);
            const ramScale = SYSTEM_TOTAL_RAM_MB;

            const gpuAvailable = gpuState !== 'unavailable';
            const gpuSleeping = gpuState === 'sleeping';
            const gpuInactive = gpuState !== 'active';
            const gpuVal = svc.gpu_pct || 0;
            const vramVal = svc.vram_mb || 0;

            ctrl.charts.gpu.col.visible = gpuAvailable;
            ctrl.charts.vram.col.visible = gpuAvailable;

            const gpuText = gpuSleeping ? '休眠' : (gpuInactive ? '-' : `${gpuVal}%`);
            const vramText = gpuInactive ? '-' : formatCompactMemory(vramVal);
            const vramRatio = (!gpuInactive && sharedVramScale > 0) ? (vramVal / sharedVramScale) : 0;

            this._updateMiniMetricChart(
                ctrl.charts.cpu,
                `${(svc.cpu_pct || 0).toFixed(1)}%`,
                cpuVals,
                cpuMax,
                false,
                (svc.cpu_pct || 0) <= 0 ? 'muted' : null,
            );
            this._updateMiniMetricChart(
                ctrl.charts.gpu,
                gpuText,
                gpuInactive ? [0] : gpuVals,
                100,
                gpuInactive,
                (gpuInactive || gpuVal <= 0) ? 'muted' : 'gpu-active',
            );
            this._updateMiniMetricChart(
                ctrl.charts.ram,
                formatCompactMemory(svc.ram_mb),
                ramVals,
                ramScale,
                false,
                (!svc.ram_mb || svc.ram_mb <= 0) ? 'muted' : null,
            );
            this._updateMiniMetricChart(
                ctrl.charts.vram,
                vramText,
                gpuInactive ? [0] : vramVals,
                sharedVramScale,
                gpuInactive,
                (gpuInactive || vramVal <= 0) ? 'muted' : (vramRatio >= 0.90 ? 'crit' : 'warn'),
            );

            ctrl.chartsRow.visible = true;
        } else {
            ctrl.chartsRow.visible = false;
        }
    }

    _createMiniMetricChart(label, rgb) {
        const col = new St.BoxLayout({
            vertical: true,
            style_class: 'pocketd-chart-col',
            x_expand: true,
        });

        const hdr = new St.BoxLayout({
            style_class: 'pocketd-chart-hdr',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        });

        hdr.add_child(new St.Label({
            text: label,
            style_class: 'pocketd-chart-label',
            x_expand: true,
            y_align: Clutter.ActorAlign.CENTER,
        }));

        const valLbl = new St.Label({
            text: '-',
            style_class: 'pocketd-chart-val muted',
            y_align: Clutter.ActorAlign.CENTER,
        });
        hdr.add_child(valLbl);

        const state = {
            values: [0],
            maxVal: 100,
            rgb,
            inactive: true,
        };

        const area = new St.DrawingArea({
            style_class: 'pocketd-chart-canvas',
            x_expand: true,
        });
        area.connect('repaint', widget => {
            const cr = widget.get_context();
            const [w, h] = widget.get_surface_size();
            if (w > 4 && h > 4) {
                drawMiniSparkline(cr, state.values, state.maxVal, w, h, state.rgb, state.inactive);
            }
            cr.$dispose();
        });

        col.add_child(hdr);
        col.add_child(area);
        return {col, valLbl, area, state};
    }

    _updateMiniMetricChart(chart, valueText, values, maxVal, inactive, accentCls = null) {
        chart.valLbl.text = valueText;
        for (const cls of ['muted', 'gpu-active', 'warn', 'crit']) {
            chart.valLbl.remove_style_class_name(cls);
        }
        if (accentCls) {
            chart.valLbl.add_style_class_name(accentCls);
        }
        chart.state.values = values;
        chart.state.maxVal = maxVal;
        chart.state.inactive = inactive;
        chart.area.queue_repaint();
    }

    _makeRowIconButton(iconName, accessibleName, extraCls, onClick) {
        const btn = new St.Button({
            style_class: extraCls ? `pocketd-action-btn ${extraCls}` : 'pocketd-action-btn',
            accessible_name: accessibleName,
            track_hover: true,
            y_align: Clutter.ActorAlign.CENTER,
            child: new St.Icon({
                icon_name: iconName,
                style_class: 'pocketd-action-icon',
            }),
        });
        btn.connect('clicked', onClick);
        return btn;
    }

    _onDestroy() {
        this._destroyed = true;
        this._cancellable.cancel();
        this._stopOpenPolling();
        this._teardownFileMonitors();
        this._clearErrorBannerTimer();
        if (this._stopAllConfirmTimerId) {
            GLib.source_remove(this._stopAllConfirmTimerId);
            this._stopAllConfirmTimerId = 0;
        }
        for (const ctrl of this._rowMap.values()) {
            if (ctrl.removeConfirmTimerId) {
                GLib.source_remove(ctrl.removeConfirmTimerId);
                ctrl.removeConfirmTimerId = 0;
            }
        }
        this._rowMap.clear();
        if (this._menuOpenId) {
            this.menu.disconnect(this._menuOpenId);
            this._menuOpenId = 0;
        }
        super._onDestroy();
    }
});

export default class PocketdExtension extends Extension {
    enable() {
        this._indicator = new PocketdIndicator(this.path);
        Main.panel.addToStatusArea(this.uuid, this._indicator);
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
