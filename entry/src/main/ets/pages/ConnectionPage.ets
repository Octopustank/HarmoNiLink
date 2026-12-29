/**
 * ConnectionPage.ets — Connection status, GPS, & paired device management
 *
 * Phase 3: per-camera "连接开关" (connection toggle, ON by default = connect +
 * auto-reconnect until switched off) replaces the old connect/disconnect
 * buttons and the global keep-alive toggle. Deleting a camera is a standard
 * HDS swipe-left action (trash icon / swipe-through).
 *
 * Layout pieces live in components/: DeviceHealthSheet (设备信息 + SLA 看板)
 * and AboutSheet (关于). The GPS card MUST stay page-internal (per-second
 * refresh; cross-file extraction froze its re-render on-device — see the
 * gpsCard @Builder note). This page owns the live state mirrors, the toggle
 * flow, the device list, and the shared half-modal.
 *
 * MessagesCommonView pattern (requires HdsNavigation ancestor).
 */
import { appLog, LOG_RETENTION_LIMIT } from '../service/AppLog';
import { bundleManager, common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { SymbolGlyphModifier, uiMaterial } from '@kit.ArkUI';
import { cameraService } from '../service/CameraService';
import { ConnectionState, CameraStateEvent } from '../service/ConnectionTypes';
import { GpsMode, GpsModePreset, GPS_MODE_PRESETS } from '../service/GpsDispatcher';
import { RatingPrompt } from '../service/RatingPrompt';
import { ConfigTransfer, ConfigSnapshot } from '../service/ConfigTransfer';
import { LogExport } from '../service/LogExport';
import { PairedCamera } from '../ble/protocol/NikonPairingEngine';
import { SlaCell } from '../data/SlaTracker';
import { HdsNavDestination, ScrollEffectType, hdsMaterial, HdsListItem, HdsNavigation, HdsNavigationTitleMode, HdsNavigationMenuItemOptions, IconStyleMode } from '@kit.UIDesignKit';
import { SwipeDeleteTriggerType } from '@hms.hds.HdsStyle';
import { DeviceHealthSheet } from '../components/DeviceHealthSheet';
import { AboutSheet } from '../components/AboutSheet';
import { CommentDialog } from '../components/CommentDialog';

const TAG = 'HarmoNiLink-ConnectionPage';

// Clears the sheet's embedded HdsNavigation MODAL title bar (same 80vp gap as
// AboutSheet / DeviceHealthSheet; see SHEET_TITLE_BAR_HEIGHT there).
const LOG_SHEET_TOP_GAP: number = 80;

// Select dropdown options derived from the mode preset table (single source).
const GPS_MODE_OPTIONS: SelectOption[] = GPS_MODE_PRESETS.map((p: GpsModePreset): SelectOption => {
  return { value: p.label };
});

/** Per-camera live state, updated from CameraStateEvent. */
interface CameraStatus {
  name: string;
  state: ConnectionState;
  message: string;
}

@Component
export struct ConnectionPage {
  @State savedCameras: PairedCamera[] = [];
  @State cameraStatuses: CameraStatus[] = [];
  @State logText: string = '';
  @State logCount: number = 0;
  @State showSheet: boolean = false; // 半模态 sheet（关于 / 设备信息）— 单实例，避免两个 bindSheet 互相干扰
  @State sheetKind: string = 'about'; // 'about' | 'info' | 'logs'
  // API 26 immersive system material for the shared half-modal sheet
  // (官方示例10). apiAvailable gates the whole 26-only uiMaterial surface so
  // the initializer is safe on API 23 devices; isImmersiveMaterialSupported
  // then accounts for 26 devices that lack the hardware capability. Undefined
  // + the page_background fallback keeps API 23 visually unchanged.
  private readonly sheetSystemMaterial: SystemUiMaterial | undefined =
    (deviceInfo.apiAvailable('26.0.0') && uiMaterial.isImmersiveMaterialSupported())
      ? new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.ULTRA_THICK })
      : undefined;

  @State infoCameraName: string = ''; // the camera whose SLA is shown
  @State slaCells: SlaCell[] = []; // materialized snapshot (frozen at open)
  // GPS data mirrored as @State so ArkUI detects changes
  @State gpsLat: string = '--';
  @State gpsLon: string = '--';
  @State gpsAlt: string = '--';
  @State gpsSats: string = '--';
  @State gpsHasFix: boolean = false;
  @State gpsTime: string = '--';
  @State gpsMode: number = GpsMode.REALTIME; // sampling mode mirror (persisted)
  @State appVersion: string = '';
  @State titleSub: string = '';
  @State owner: string = 'none'; // synced from cameraService — drives @State re-render
  @State controllerName: string = ''; // per-install name shown on the camera
  // Bumped ONLY when a toggle must visually snap back after a refused flip.
  // Part of the ForEach key: normal list reloads keep keys stable so toggles
  // are NOT recreated (recreation in the same frame as the touch kills the
  // switch animation and can desync the visual from the persisted flag).
  @State revertTick: number = 0;
  private scroller: Scroller = new Scroller();
  // Drives the shared half-modal sheet content (关于 / 设备信息). The sheet's
  // embedded HdsNavigation binds to it (bindToScrollable) so the sheet's own
  // title bar gets the same dynamic gradient-blur scroll effect as the main
  // pages' title bars.
  private sheetScroller: Scroller = new Scroller();
  // Plain field, same rationale as MainPage.pathStack: the embedded
  // HdsNavigation owns it, nobody else consumes it.
  private sheetPathStack: NavPathStack = new NavPathStack();
  // Drives the inner paired-device List. Used to collapse an expanded
  // swipe row (HdsListItem left-swipe menu) when the outer page Scroll moves
  // — ArkUI's native "滚动即收起" only fires on the List's OWN scroll, and
  // here the page scrolls via the outer Scroll, so we trigger it explicitly.
  private listScroller: ListScroller = new ListScroller();
  private gpsTimer: number = -1;
  private offStateListener: (() => void) | null = null;
  private offLogListener: (() => void) | null = null;

  aboutToAppear(): void {
    appLog.info(TAG, '[CHECKPOINT] ConnectionPage aboutToAppear');
    this.loadAppVersion();
    this.loadSavedCameras();
    this.controllerName = cameraService.getControllerName();
    this.offStateListener = cameraService.setStateListener((event: CameraStateEvent) => {
      // Sync owner first — all derived helpers depend on @State reactivity
      this.owner = cameraService.getOwner();
      if (event.cameraName !== '') {
        this.updateCameraStatus(event.cameraName, event.state, event.message);
      }
      // Title bar subtitle — show progress only for our own operations
      if (cameraService.isPairingBonding()) {
        this.titleSub = '正在经典蓝牙绑定';
      } else if (event.cameraName !== '' && (event.state === ConnectionState.Scanning
        || event.state === ConnectionState.Connecting || event.state === ConnectionState.Discovering
        || event.state === ConnectionState.Pairing || event.state === ConnectionState.Bonding)) {
        this.titleSub = `正在连接 ${event.cameraName}…`;
      } else {
        this.titleSub = '';
      }
      if (event.state === ConnectionState.Ready || event.state === ConnectionState.Idle) {
        this.loadSavedCameras();
      }
    });
    this.offLogListener = appLog.onChange(() => { this.refreshLogView(); });
    this.gpsTimer = setInterval(() => { this.syncGps(); }, 1000);
    // GPS sampling mode mirror — re-read once prefs have certainly landed.
    this.gpsMode = cameraService.getGpsModeSync();
    cameraService.whenPrefsReady().then((): void => {
      this.gpsMode = cameraService.getGpsModeSync();
    });
    // prefs init is async — the first loadSavedCameras() may see an empty
    // cache. Re-read once it has certainly settled (also triggers reconcile).
    setTimeout(() => { this.loadSavedCameras(); }, 1500);
  }

  aboutToDisappear(): void {
    if (this.gpsTimer !== -1) { clearInterval(this.gpsTimer); this.gpsTimer = -1; }
    if (this.offStateListener) { this.offStateListener(); this.offStateListener = null; }
    if (this.offLogListener) { this.offLogListener(); this.offLogListener = null; }
  }

  private updateCameraStatus(name: string, state: ConnectionState, message: string): void {
    const next = this.cameraStatuses.map((c) =>
      c.name === name ? { name, state, message } as CameraStatus : c);
    const found = this.cameraStatuses.some((c) => c.name === name);
    this.cameraStatuses = found ? next : [...this.cameraStatuses, { name, state, message } as CameraStatus];
  }

  private getCameraStatus(name: string): CameraStatus | undefined {
    return this.cameraStatuses.find((c) => c.name === name);
  }

  /** 定位模式说明 dialog — the Select shows only names; the trade-offs
   *  (accuracy vs battery per mode) live here. */
  private showModeInfo(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: '定位模式说明',
      message: [
        '精确：卫星定位，约 10 秒更新一次，精度较高，但更加耗电。熄屏使用时整机功耗与手机亮屏空放相当。',
        '',
        '省电：网络定位，约 10 分钟保底更新一次，精度较低，但更加省电。整机功耗与不运行本应用相当。'
      ].join('\n'),
      buttons: [{ text: '知道了', color: $r('app.color.brand') }]
    }).catch((e: Error) => {
      appLog.warn(TAG, `mode info dialog err: ${e.message}`);
    });
  }

  /** GPS sampling mode switch (GPS card footer). Applies + persists via the
   *  service; the dispatcher re-subscribes and the SLA freshness window
   *  follows. */
  private onGpsModeChange(mode: GpsMode): void {
    if (mode === this.gpsMode) return;
    cameraService.setGpsMode(mode);
    this.gpsMode = mode;
    try {
      this.getUIContext().getPromptAction().showToast({
        message: GPS_MODE_PRESETS[mode].toast, duration: 2500
      });
    } catch (e) {
      appLog.warn(TAG, `mode toast err: ${(e as Error).message}`);
    }
  }

  private syncGps(): void {
    const gps = cameraService.gpsData;
    // Lat/lon/altitude default to 0 (not '--') in GpsData, so guard on the
    // real "have we ever gotten a fix" flag. Without it, the row flashes
    // 0.000000 on launch until the first location arrives.
    const noFix = !gps.hasFix;
    this.gpsLat = noFix ? '--' : gps.latitude.toFixed(6);
    this.gpsLon = noFix ? '--' : gps.longitude.toFixed(6);
    this.gpsAlt = noFix ? '--' : `${gps.altitude.toFixed(1)} m`;
    this.gpsSats = gps.satellites >= 0 ? `${gps.satellites}` : '--';
    this.gpsHasFix = gps.hasFix;
    this.gpsTime = gps.lastUpdateTime;
  }

  /**
   * Per-camera connection toggle (Phase 3). ON = connect and keep reconnecting
   * until switched off; OFF = disconnect and stop reconnecting.
   */
  private onConnectToggle(cam: PairedCamera, on: boolean): void {
    if (on) {
      if (cameraService.isPairingBonding()) {
        // Classic bonding holds the radio exclusively — defer a new connect.
        // (A pairing scan/handshake runs in parallel, so only bonding blocks.)
        try {
          this.getUIContext().getPromptAction().showToast({ message: '正在经典蓝牙绑定，请稍后再开启连接', duration: 2000 });
        } catch (e) {
          appLog.warn(TAG, `bonding toast err: ${(e as Error).message}`);
        }
        this.revertToggle();
        return;
      }
      // Already connected/connecting — just persist the intent.
      if (cameraService.isCameraConnected(cam.name) || cameraService.isCameraBusy(cam.name)) {
        cameraService.setKeepAlive(cam.name, true);
        return;
      }
      if (!cameraService.canConnectMore()) {
        try {
          this.getUIContext().getPromptAction().showToast({
            message: `已达连接上限（${cameraService.getConnectedCount()} 台），请先关闭其他相机的连接开关`, duration: 2500
          });
        } catch (e) {
          appLog.warn(TAG, `limit toast err: ${(e as Error).message}`);
        }
        this.revertToggle();
        return;
      }
      // Beyond the field-tested count: warn (dismissable), then connect.
      // "不再提示" persists the dismissal; plain "继续" warns again next time.
      if (cameraService.shouldWarnMultiCam()) {
        this.getUIContext().getPromptAction().showDialog({
          title: '连接更多设备',
          message: '连接更多设备不保证稳定性，且可能增加耗电。',
          buttons: [
            { text: '不再提示', color: $r('app.color.text_secondary') },
            { text: '继续', color: $r('app.color.brand') }
          ]
        }).then((result) => {
          if (result.index === 0) {
            cameraService.markMultiCamWarned();
          }
          this.startPendingConnect(cam);
        }).catch((e: Error) => {
          appLog.warn(TAG, `Multi-cam warn dialog err: ${e.message}`);
          this.startPendingConnect(cam); // dialog failed — don't block the user
        });
        return;
      }
      this.startPendingConnect(cam);
    } else {
      // OFF: stop auto-reconnect, then drop the link if one exists.
      cameraService.setKeepAlive(cam.name, false);
      if (cameraService.isCameraConnected(cam.name) || cameraService.isCameraBusy(cam.name)) {
        cameraService.disconnect(cam.name);
      }
    }
  }

  /**
   * Persist the ON intent and run the connect chain: permissions → (one-time
   * first-connect hint dialog) → startReconnect. Every async continuation
   * re-checks the persisted flag so flipping the toggle OFF mid-flight aborts
   * the chain (ghost guard), while a fresh ON never aborts itself.
   */
  private startPendingConnect(cam: PairedCamera): void {
    cameraService.setKeepAlive(cam.name, true);
    // Connecting needs BLE + location permissions — request on demand
    cameraService.requestPermissionsIfNeeded().then((granted: boolean) => {
      // Ghost guard: turned OFF while this chain was in flight — abort.
      if (!cameraService.isKeepAlive(cam.name)) return;
      if (!granted) {
        this.getUIContext().getPromptAction().showToast({ message: '需要蓝牙和位置权限才能连接', duration: 2500 });
        cameraService.setKeepAlive(cam.name, false);
        this.revertToggle();
        return;
      }
      // One-time hint on first connect: camera "关闭时发送" + auto-reconnect
      if (!cameraService.wasConnectHintShown()) {
        cameraService.markConnectHintShown();
        this.getUIContext().getPromptAction().showDialog({
          title: '连接提示',
          message: '为获得稳定连接，推荐：\n\n1. 在相机设置中开启「关闭时发送」——相机休眠/关机后仍保持连接，本 App 可自动重连。\n\n2. 确保定位权限设为「始终允许」——应用在后台时才能持续下发 GPS。',
          buttons: [{ text: '继续连接', color: $r('app.color.brand') }]
        }).then(() => {
          // Re-check after the dialog too — it can stay up for a long time.
          if (cameraService.isKeepAlive(cam.name)) {
            cameraService.startReconnect(cam);
          }
        }).catch((e: Error) => {
          appLog.warn(TAG, `Connect hint dialog err: ${e.message}`);
        });
      } else {
        cameraService.startReconnect(cam);
      }
    });
  }

  /** A toggle was refused — bump the key so it visually snaps back to the
   * persisted flag (the only case where a toggle must be recreated). */
  private revertToggle(): void {
    this.revertTick++;
  }

  /**
   * Keep-alive cameras that are neither connected, connecting, NOR waiting in
   * the reconnect backoff get their connection started (app start / page
   * revisit / after prefs settle). A camera sitting out a backoff window owns
   * its own retry schedule — restarting it here would bypass the backoff and
   * make unrelated events (another camera's cancel, pairing completion) fire
   * connects at random-looking moments.
   */
  private reconcileConnections(): void {
    if (cameraService.isPairingBonding()) return; // only classic bonding blocks
    for (const cam of this.savedCameras) {
      if (!cam.keepAlive) continue;
      if (cameraService.isCameraConnected(cam.name) || cameraService.isCameraBusy(cam.name)) continue;
      if (cameraService.isCameraReconnectPending(cam.name)) continue; // backoff owns it
      if (!cameraService.canConnectMore()) break; // cap reached — stop here
      cameraService.startReconnect(cam); // service re-checks cap/owner internally
    }
  }

  private async loadSavedCameras(): Promise<void> {
    try {
      const cams = await cameraService.getSavedCameras();
      this.savedCameras = cams.slice(); // new array ref so ForEach re-diffs
      this.reconcileConnections();
    }
    catch (e) { appLog.warn(TAG, `loadSavedCameras err: ${JSON.stringify(e)}`); }
  }

  private loadAppVersion(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.appVersion = `NiLink v${info.versionName}`;
    } catch (e) {
      this.appVersion = '';
    }
  }

  private onForget(cam: PairedCamera): void {
    this.getUIContext().getPromptAction().showDialog({
      title: '删除已配对设备',
      message: `确定删除「${cam.name}」？\n\n删除后需同时在系统蓝牙设置和相机端清除配对信息，否则可能无法重新连接。`,
      buttons: [
        { text: '取消', color: $r('app.color.brand') },
        { text: '删除', color: $r('app.color.danger') }
      ]
    }).then((result) => {
      if (result.index === 1) {
        // removeCamera() aborts any in-flight connect/pair itself (no ghost
        // connection keeps running after the record is gone).
        cameraService.removeCamera(cam.name).then(() => this.loadSavedCameras())
          .catch((e: Error) => appLog.warn(TAG, `Forget err: ${e.message}`));
      }
    }).catch((err: Error) => {
      appLog.warn(TAG, `Forget dialog err: ${err.message}`);
    });
  }

  /** Open the SLA/device-info half-modal — freeze the materialized snapshot
   * BEFORE flipping the sheet. Never read getSlaTimeline inside a @Builder:
   * the state listener re-runs it and shifts the 2h window. */
  private onShowInfo(cam: PairedCamera): void {
    this.infoCameraName = cam.name;
    // Synchronous first pass — if this tracker never loaded (first open after
    // app start), this is empty; the await below re-materializes once the disk
    // read settles and refreshes @State, so the FIRST open already shows data.
    this.slaCells = cameraService.getSlaTimeline(cam.name);
    this.sheetKind = 'info';
    this.showSheet = true;
    const name = cam.name;
    cameraService.getSlaTimelineLoaded(name).then((cells: SlaCell[]): void => {
      // Guard: only refresh if this sheet is still open on the SAME camera.
      if (this.sheetKind === 'info' && this.infoCameraName === name) {
        this.slaCells = cells;
      }
    });
  }

  private openAboutSheet(): void {
    this.sheetKind = 'about';
    this.showSheet = true;
  }

  // ==== 关于 sheet actions (own the page's UIContext for dialogs/toasts) ====

  private openExternalLink(url: string): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ctx.openLink(url, { appLinkingOnly: false })
      .then(() => {})
      .catch((e: Error) => { appLog.warn(TAG, `openLink fail: ${e.message}`); });
  }

  private onAboutLicense(): void {
    this.openExternalLink('https://license.coscl.org.cn/MulanPSL2');
  }

  private onAboutRepo(): void {
    this.openExternalLink('https://github.com/Octopustank/HarmoNiLink');
  }

  private onAboutComment(): void {
    CommentDialog.show(this.getUIContext(), false); // user-initiated — failures toast
  }

  /** 关于 → 删除连接健康度日志: clears all persisted SLA timelines (2h 窗口
   * 与各相机 tracker), destructive so it asks for confirmation. */
  private onAboutClearSla(): void {
    this.getUIContext().getPromptAction().showDialog({
      title: '删除连接健康度日志',
      message: '将清除所有相机的「过去 2 小时连接健康度」记录，且无法恢复。确定删除？',
      buttons: [
        { text: '取消', color: $r('app.color.text_secondary') },
        { text: '删除', color: $r('app.color.danger') }
      ]
    }).then((result) => {
      if (result.index === 1) {
        cameraService.clearAllSla();
        // Drop the frozen snapshot too — a later health-sheet open must not
        // show stale cells.
        this.slaCells = [];
        this.getUIContext().getPromptAction().showToast({ message: '已删除连接健康度日志', duration: 2000 });
      }
    }).catch((err: Error) => {
      appLog.warn(TAG, 'Clear SLA dialog err: ' + err.message);
    });
  }

  /** 关于 → 导出配置: warns that the file carries pairing credentials,
   *  then opens the system save picker. */
  private onAboutExport(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    cameraService.getSavedCameras().then(async (cams: PairedCamera[]) => {
      if (cams.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: '当前没有已配对的相机，无需导出', duration: 2000 });
        return;
      }
      this.getUIContext().getPromptAction().showDialog({
        title: '导出配置',
        message: `将导出当前设备名与 ${cams.length} 台已配对相机的记录，用于重装或换机后免重新配对（需系统蓝牙与相机端的配对仍然保留）。\n\n配置文件包含配对凭据，请妥善保管、不要分享。`,
        buttons: [
          { text: '取消', color: $r('app.color.text_secondary') },
          { text: '导出', color: $r('app.color.brand') }
        ]
      }).then(async (result) => {
        if (result.index !== 1) return;
        try {
          const name = await ConfigTransfer.exportConfig(ctx, cameraService.getControllerName(), cams);
          if (name !== '') {
            this.getUIContext().getPromptAction().showToast({ message: `已导出 ${cams.length} 台相机的配置`, duration: 2500 });
          }
        } catch (e) {
          this.getUIContext().getPromptAction().showToast({ message: (e as Error).message, duration: 2500 });
        }
      }).catch((err: Error) => {
        appLog.warn(TAG, 'export dialog err: ' + err.message);
      });
    }).catch((err: Error) => {
      appLog.warn(TAG, 'export getSavedCameras err: ' + err.message);
    });
  }

  /** 关于 → 导入配置: pick + strict-validate the file, confirm the
   *  destructive overwrite (device name, camera list, SLA history), apply. */
  private onAboutImport(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ConfigTransfer.importConfig(ctx).then((snap: ConfigSnapshot | null) => {
      if (!snap) return; // cancelled
      const curCount = this.savedCameras.length;
      this.getUIContext().getPromptAction().showDialog({
        title: '导入配置',
        message: `将覆盖当前设置：\n· 设备名 → ${snap.controllerName}\n· 已配对相机 → ${snap.cameras.length} 台（替换当前 ${curCount} 台）\n· 清空全部连接健康度记录\n\n此操作不可撤销。请确认系统蓝牙与相机端的配对仍然存在。`,
        buttons: [
          { text: '取消', color: $r('app.color.text_secondary') },
          { text: '导入', color: $r('app.color.danger') }
        ]
      }).then(async (result) => {
        if (result.index !== 1) return;
        try {
          await cameraService.applyImportedConfig(snap.controllerName, snap.cameras);
          this.slaCells = [];
          // The GPS-card mirror is otherwise only refreshed in aboutToAppear.
          this.controllerName = cameraService.getControllerName();
          await this.loadSavedCameras(); // refresh the list + reconcile
          this.getUIContext().getPromptAction().showToast({
            message: `已导入配置：${snap.cameras.length} 台相机，打开连接开关即可重连`,
            duration: 3000
          });
        } catch (e) {
          appLog.warn(TAG, 'applyImportedConfig err: ' + (e as Error).message);
          this.getUIContext().getPromptAction().showToast({ message: '导入失败，请重试', duration: 2500 });
        }
      }).catch((err: Error) => {
        appLog.warn(TAG, 'import dialog err: ' + err.message);
      });
    }).catch((e: Error) => {
      // Strict-validation rejections carry user-readable reasons.
      this.getUIContext().getPromptAction().showToast({ message: e.message, duration: 3000 });
    });
  }

  private onAboutReset(): void {
    cameraService.resetOnboarding();
    try {
      this.getUIContext().getPromptAction().showToast({ message: '已重置引导提示，下次操作将重新显示', duration: 2500 });
    } catch (e) {
      appLog.warn(TAG, `reset toast err: ${(e as Error).message}`);
    }
  }

  private getInfoCamera(): PairedCamera | undefined {
    return this.savedCameras.find((c) => c.name === this.infoCameraName);
  }

  private stateColor(state: ConnectionState): ResourceColor {
    if (state === ConnectionState.Ready) return $r('app.color.success');
    if (state === ConnectionState.Error) return $r('app.color.danger');
    if (state === ConnectionState.Idle) return $r('app.color.text_secondary');
    return $r('app.color.warning');
  }

  private stateLabel(state: ConnectionState): string {
    if (state === ConnectionState.Ready) return '已连接';
    if (state === ConnectionState.Error) return '连接错误';
    if (state === ConnectionState.Idle) return '未连接';
    if (state === ConnectionState.Scanning) return '扫描中';
    if (state === ConnectionState.Connecting) return '连接中';
    if (state === ConnectionState.Discovering) return '发现服务';
    if (state === ConnectionState.Pairing) return '配对中';
    if (state === ConnectionState.Bonding) return '绑定中';
    return state;
  }

  /**
   * Status line under the camera name. While the toggle is ON but the link is
   * down (waiting / auto-reconnecting), show the live message instead of a
   * bare "未连接" — the toggle promises a connection, so say where it is.
   */
  private cameraStateText(cam: PairedCamera): string {
    const status = this.getCameraStatus(cam.name);
    const st = status?.state ?? ConnectionState.Idle;
    if (st === ConnectionState.Idle && cam.keepAlive) {
      const msg = status?.message ?? '';
      return msg !== '' ? msg : '待连接';
    }
    return this.stateLabel(st);
  }

  /** Always-present GPS card — stable layout, no jump on connect/disconnect.
   * The status light is ALWAYS visible (grey = nothing connected, yellow =
   * acquiring / connecting, green = heartbeat running with a fix) and
   * replaces the old 定位 row.
   *
   * MUST stay a page-internal @Builder + page-internal GpsRow: this card is
   * the only UI fed by per-second @State updates. Two on-device experiments
   * (2026-08-29, see AGENTS.md) mapped exactly which cross-file channels
   * freeze: params bound as a DIRECT state reference (@Prop value / @Builder
   * literal / @ObjectLink) all stop updating in AOT builds, while a METHOD-
   * CALL param (re-evaluated on every parent re-render) survives. Simulators
   * only render the initial '--' state and cannot catch any of this. Do NOT
   * extract it again. */
  @Builder gpsCard() {
    Column() {
      Row() {
        Text('GPS 信息').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
        Blank()
        Row().width(8).height(8).borderRadius(4).backgroundColor(this.gpsLightColor())
        Text(this.gpsLightLabel()).fontSize(11).fontColor(this.gpsLightColor()).margin({ left: 6 })
      }.width('100%').margin({ bottom: 10 })
      GpsRow({ label: '配对名称', value: this.controllerName })
      Divider().strokeWidth(0.5).color($r('app.color.divider')).margin({ top: 4, bottom: 6 })
      GpsRow({ label: '纬度', value: this.gpsLat })
      GpsRow({ label: '经度', value: this.gpsLon })
      GpsRow({ label: '海拔', value: this.gpsAlt })
      GpsRow({ label: '卫星数', value: this.gpsSats })
      GpsRow({ label: '更新时间', value: this.gpsTime })
      Divider().strokeWidth(0.5).color($r('app.color.divider')).margin({ top: 8, bottom: 8 })
      Row() {
        Text('定位模式').fontSize(13).fontColor($r('app.color.text_secondary')).width(64)
        Blank()
        Select(GPS_MODE_OPTIONS)
          .selected(this.gpsMode)
          .value(GPS_MODE_PRESETS[this.gpsMode].label)
          .font({ size: 13 })
          .fontColor($r('app.color.text_primary'))
          .onSelect((index: number) => {
            if (index >= 0 && index < GPS_MODE_PRESETS.length) {
              this.onGpsModeChange(index);
            }
          })
        SymbolGlyph($r('sys.symbol.info_circle'))
          .fontSize(22)
          .fontColor([$r('app.color.text_secondary')])
          .margin({ left: 12 })
          .padding(4)
          .onClick(() => { this.showModeInfo(); })
      }.width('100%')
    }
    .width('100%').alignItems(HorizontalAlign.Start)
    .padding({ left: 16, right: 16, top: 12, bottom: 16 })
    .borderRadius(16).backgroundColor($r('app.color.card_background'))
    .shadow({ radius: 12, color: '#0D000000', offsetY: 2 })
    .margin({ top: 12 })
  }

  private anyCameraReady(): boolean {
    return this.cameraStatuses.some((c) => c.state === ConnectionState.Ready);
  }

  private anyCameraBusy(): boolean {
    return this.cameraStatuses.some((c) => c.state !== ConnectionState.Ready && c.state !== ConnectionState.Idle);
  }

  private gpsLightColor(): ResourceColor {
    if (this.anyCameraReady()) {
      return this.gpsHasFix ? $r('app.color.success') : $r('app.color.warning');
    }
    if (this.anyCameraBusy()) return $r('app.color.warning'); // connecting / acquiring
    return $r('app.color.text_secondary'); // nothing connected — grey
  }

  private gpsLightLabel(): string {
    if (this.anyCameraReady()) {
      return this.gpsHasFix ? '定位下发中' : '正在获取';
    }
    if (this.anyCameraBusy()) return '正在连接';
    return '未连接';
  }

  @Builder pairingNotice() {
    Column() {
      Row({ space: 8 }) {
        Row().width(8).height(8).borderRadius(4).backgroundColor($r('app.color.warning'))
        Text('正在经典蓝牙绑定，连接操作已暂停').fontSize(13).fontColor($r('app.color.warning'))
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start)
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .borderRadius(16).backgroundColor($r('app.color.card_background'))
    .shadow({ radius: 12, color: '#0D000000', offsetY: 2 })
    .margin({ bottom: 12 })
  }

  @Builder savedDevicesSection() {
    Column() {
      Text('已配对设备').fontSize(14).fontColor($r('app.color.text_secondary'))
        .margin({ left: 12, bottom: 2, top: 28 }).alignSelf(ItemAlign.Start).fontWeight(500)
      Text('左滑菜单可以查看设备连接健康度和删除设备')
        .fontSize(11).fontColor($r('app.color.text_secondary'))
        .margin({ left: 12, bottom: 8 }).alignSelf(ItemAlign.Start)
      if (this.savedCameras.length > 0) {
        // One table card: rows separated by dividers inside a single card
        // (swipe-to-delete is per row via HdsListItem).
        Column() {
          List({ scroller: this.listScroller }) {
            ForEach(this.savedCameras, (cam: PairedCamera, i: number) => {
              HdsListItem({
                customItemBuilder: (): void => { this.cameraRow(cam, i < this.savedCameras.length - 1); },
                swipeActionOptions: {
                  icons: [
                    {
                      icon: new SymbolGlyphModifier($r('sys.symbol.info_circle'))
                        .fontColor([$r('app.color.card_background')]).fontSize(16),
                      backgroundColor: $r('app.color.text_secondary'),
                      onAction: () => { this.onShowInfo(cam); }
                    }
                  ],
                  deleteIconOptions: {
                    onAction: () => { this.onForget(cam); }
                  },
                  fullDeleteOptions: {
                    isFullDelete: true, // swipe through the card to delete
                    onFullDeleteAction: () => { this.onForget(cam); }
                  },
                  // 轻滑即触发删除/展开，避免必须划到屏幕边缘才能删除（真机反馈阈值偏大）
                  deleteTriggerType: SwipeDeleteTriggerType.EASY_TRIGGER
                }
              })
            }, (cam: PairedCamera) => `${cam.name}_${this.savedCameras.length}_${this.revertTick}`)
          }
          .width('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.None)
        }
        .width('100%').backgroundColor($r('app.color.card_background')).borderRadius(16).padding(4)
        .shadow({ radius: 12, color: '#0D000000', offsetY: 2 })
      } else {
        Column() { Text('暂无已配对设备').fontSize(13).fontColor($r('app.color.text_secondary')).textAlign(TextAlign.Center) }
        .width('100%').height(48).justifyContent(FlexAlign.Center).backgroundColor($r('app.color.card_background')).borderRadius(16)
        .padding({ left: 8, right: 8 })
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  /** One table row: name + live state on the left, connection toggle on the
   * right; optional trailing divider separates rows inside the shared card. */
  @Builder cameraRow(cam: PairedCamera, withDivider: boolean) {
    Column() {
      Row() {
        Column() {
          Text(cam.name).fontSize(16).fontWeight(500).fontColor($r('app.color.text_primary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Row({ space: 6 }) {
            Row().width(6).height(6).borderRadius(3).backgroundColor(this.stateColor(this.getCameraStatus(cam.name)?.state ?? ConnectionState.Idle))
            Text(this.cameraStateText(cam))
              .fontSize(11).fontColor(this.stateColor(this.getCameraStatus(cam.name)?.state ?? ConnectionState.Idle))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.margin({ top: 3 })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: cam.keepAlive })
        // Always interactive: turning OFF is a cancel and must work even
        // while the pairing tab owns the radio (the ON direction refuses
        // with a toast in onConnectToggle instead of a dead switch).
        .onChange((on: boolean) => { this.onConnectToggle(cam, on); })
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .alignItems(VerticalAlign.Center)

      if (withDivider) {
        Divider().strokeWidth(0.5).color($r('app.color.divider')).margin({ left: 12, right: 12 })
      }
    }
  }

  @Builder logSection() {
    // Horizontal inset for the pressed highlights comes from the card's own
    // padding — margin on a width('100%') child is unreliable (observed: the
    // highlight shifted right / stuck to an edge). Vertical rhythm is per-row.
    Column() {
      // 关于 — settings-style row with chevron (half-modal sheet)
      Row() {
        Text('关于').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary')).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(18).fontColor([$r('app.color.text_secondary')])
      }
      .width('100%').padding({ left: 8, right: 8, top: 14, bottom: 14 })
      .margin({ top: 4, bottom: 4 })
      .borderRadius(16)
      .stateStyles({
        pressed: { .backgroundColor($r('app.color.press_feedback')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .onClick(() => { this.openAboutSheet(); })

      Divider().strokeWidth(0.5).color($r('app.color.divider')).margin({ left: 8, right: 8 })

      // 日志 — half-modal sheet (same shared sheet as 关于 / 设备信息)
      Row() {
        Text('日志').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary')).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(18).fontColor([$r('app.color.text_secondary')])
      }
      .width('100%').padding({ left: 8, right: 8, top: 14, bottom: 14 })
      .margin({ top: 4, bottom: 4 })
      .borderRadius(16)
      .stateStyles({
        pressed: { .backgroundColor($r('app.color.press_feedback')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .onClick(() => { this.openLogSheet(); })
    }
    .width('100%').alignItems(HorizontalAlign.Start)
    .padding({ left: 4, right: 4 })
    .borderRadius(16).backgroundColor($r('app.color.card_background'))
    .shadow({ radius: 12, color: '#0D000000', offsetY: 2 })
    .margin({ top: 12 })
  }

  private refreshLogView(): void {
    if (!this.showSheet || this.sheetKind !== 'logs') return;
    this.logText = appLog.formatForUi();
    this.logCount = appLog.count();
  }

  private openLogSheet(): void {
    this.sheetKind = 'logs';
    this.logText = appLog.formatForUi();
    this.logCount = appLog.count();
    this.showSheet = true;
  }

  private onExportLogs(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    LogExport.exportLogs(ctx).then((name: string) => {
      if (name === '') return; // user cancelled
      this.getUIContext().getPromptAction().showToast({ message: '已导出日志', duration: 2500 });
    }).catch((e: Error) => {
      this.getUIContext().getPromptAction().showToast({ message: e.message, duration: 3000 });
    });
  }

  private sheetTitle(): string {
    if (this.sheetKind === 'about') return '关于';
    if (this.sheetKind === 'logs') return '日志';
    return '设备信息';
  }

  private sheetMenuItems(): Array<HdsNavigationMenuItemOptions> {
    const items: Array<HdsNavigationMenuItemOptions> = [];
    if (this.sheetKind === 'logs') {
      items.push({
        content: {
          label: '导出日志',
          icon: $r('sys.symbol.save'),
          isEnabled: true,
          type: IconStyleMode.SMALL,
          action: (): void => { this.onExportLogs(); }
        }
      });
    }
    items.push({
      content: {
        label: 'close',
        isEnabled: true,
        type: IconStyleMode.SMALL,
        action: (): void => { this.showSheet = false; }
      }
    });
    return items;
  }

  /** Log sheet content: header context + retained AppLog lines in one
   *  selectable text block. Kept page-internal (per-second GPS state lives
   *  here; cross-file components freeze direct state binds on-device). */
  @Builder logSheet() {
    Scroll(this.sheetScroller) {
      Column() {
        Blank().height(LOG_SHEET_TOP_GAP).width('100%')
        Column() {
          Row() {
            Text('运行日志').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
            Blank()
            Text(`共 ${this.logCount} 条`).fontSize(12).fontColor($r('app.color.text_secondary'))
          }.width('100%')
          Text(`仅保留最近 ${LOG_RETENTION_LIMIT} 条，超出后自动丢弃最早记录；展示与导出使用同一份日志`)
            .fontSize(12).fontColor($r('app.color.text_secondary')).width('100%').margin({ top: 4 })
          Divider().strokeWidth(0.5).color($r('app.color.divider')).margin({ top: 8, bottom: 8 })
          if (this.logCount > 0) {
            Text(this.logText)
              .fontSize(11).lineHeight(16)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
              .copyOption(CopyOptions.LocalDevice)
          } else {
            Text('暂无日志').fontSize(12).fontColor($r('app.color.text_secondary'))
          }
        }
        .width('100%').alignItems(HorizontalAlign.Start)
        .padding({ left: 16, right: 16, top: 14, bottom: 16 })
        .borderRadius(16).backgroundColor($r('app.color.card_background'))
        Blank().layoutWeight(1)
      }
      .width('100%').padding({ left: 16, right: 16, bottom: 24 })
    }
    .width('100%').height('100%')
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .onAppear(() => {
      setTimeout(() => { this.sheetScroller.scrollEdge(Edge.Bottom); }, 80);
    })
  }

  /** Single bindSheet content dispatcher — one sheet instance serving the
   * 关于, 设备信息 and 日志 sheets. Two chained bindSheet($$...) calls on one node
   * fight over the same show state (点关于不弹、点信息弹关于的错乱).
   *
   * Each sheet embeds an HdsNavigation whose title bar carries the same recipe
   * as the main pages (GRADIENT_BLUR + ADAPTIVE light-sense material). That is
   * the ONLY ArkUI mechanism with a gradient-blur title bar — the sheet's
   * built-in `title` (SheetTitleOptions) renders its own opaque uniform bar and
   * is outside SheetOptions.systemMaterial's documented scope (panel-level:
   * backgroundColor/borderColor/borderWidth/shadow), which is exactly the bug
   * seen on-device. The nav binds to the sheet content's scroller so its
   * gradient blur follows the scroll, and the title row doubles as the sheet's
   * pull-to-dismiss drag zone (replacing dragBar). Sheet-level light sense
   * stays on the panel via SheetOptions.systemMaterial (ULTRA_THICK). */
  @Builder sheetContent() {
    HdsNavigation(this.sheetPathStack) {
      if (this.sheetKind === 'about') {
        AboutSheet({
          appVersion: this.appVersion,
          scroller: this.sheetScroller,
          onLicense: (): void => { this.onAboutLicense(); },
          onRepo: (): void => { this.onAboutRepo(); },
          onComment: (): void => { this.onAboutComment(); },
          onExport: (): void => { this.onAboutExport(); },
          onImport: (): void => { this.onAboutImport(); },
          onClearSla: (): void => { this.onAboutClearSla(); },
          onReset: (): void => { this.onAboutReset(); }
        })
      } else if (this.sheetKind === 'logs') {
        this.logSheet()
      } else {
        DeviceHealthSheet({
          scroller: this.sheetScroller,
          cameraName: this.getInfoCamera()?.name ?? this.infoCameraName,
          cameraAddress: this.getInfoCamera()?.address ?? '--',
          stateText: this.stateLabel(this.getCameraStatus(this.infoCameraName)?.state ?? ConnectionState.Idle),
          slaCells: this.slaCells
        })
      }
    }
    .width('100%').height('100%')
    .hideBackButton(true)
    .hideToolBar(true)
    .mode(NavigationMode.Stack)
    // MODAL: the purpose-built half-modal title bar (官方 半模态标题栏样式) —
    // a fixed compact 56vp title (main title only), NOT the large collapsing
    // FREE title that sat low and only shrank on scroll (reported on-device as
    // 不好的 default). The gradient-blur + light-sense recipe is kept.
    .titleMode(HdsNavigationTitleMode.MODAL)
    .titleBar({
      content: {
        title: { mainTitle: this.sheetTitle() },
        // Close lives in the MODAL title bar's right icon slot (IconStyleMode.
        // SMALL with no icon resource = the default close affordance), so the
        // sheet's own showClose is turned off to avoid a duplicate X. The log
        // sheet adds a save icon next to it to export the log buffer.
        menu: {
          value: this.sheetMenuItems()
        }
      },
      style: {
        scrollEffectOpts: { scrollEffectType: ScrollEffectType.GRADIENT_BLUR },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
        },
      },
    })
    .bindToScrollable([this.sheetScroller])
  }

  build() {
    HdsNavDestination() {
      Scroll(this.scroller) {
        Column() {
          Blank().height(56)

          if (cameraService.isPairingBonding()) { this.pairingNotice() }
          this.gpsCard()

          Text('需要后台下发数据，请在系统设置中允许始终定位')
            .fontSize(12).fontColor($r('app.color.text_secondary'))
            .width('100%').textAlign(TextAlign.Center).padding({ left: 4, right: 4 })
            .margin({ top: 12 })
            .lineHeight(16)

          this.savedDevicesSection()
          Text('连接开关打开的相机将保持连接\n找不到相机？请先前往「配对」页面搜索、配对设备')
            .fontSize(12).fontColor($r('app.color.text_secondary'))
            .textAlign(TextAlign.Center).width('100%').padding({ top: 4, bottom: 4 })
            .margin({ top: 12 })
          this.logSection()
          Blank().layoutWeight(1)
        }
        // bottom 72 = 56 tab-bar clearance + 16 floating-window barBottomMargin
        // (MainPage TAB_BAR_BOTTOM_MARGIN_FLOATING), STATICALLY merged: the
        // floating-window inset is rare and the full-screen cost is 16vp of
        // imperceptible bottom whitespace — not worth a live state pipeline.
        .padding({ left: 16, right: 16, bottom: 72 })
      }
      .height('100%')
      .edgeEffect(EdgeEffect.Spring)
      .scrollBar(BarState.Off)
      // Collapse any expanded swipe row when the user starts scrolling the
      // page. The paired-device List can't self-scroll (it has no fixed
      // height, lives inside a card), so ArkUI's built-in "scroll = close
      // swipe" never fires here — trigger it on the page scroll instead.
      .onScrollStart(() => {
        // Only safe to call when the paired-device List actually exists and
        // has bound this scroller (i.e. there is >=1 paired camera). With no
        // devices the List is never created, the scroller stays unbound, and
        // calling closeAllSwipeActions() throws BusinessError 100004 and
        // crashes the app inside the framework scroll callback.
        if (this.savedCameras.length === 0) return;
        try {
          this.listScroller.closeAllSwipeActions();
        } catch (e) {
          appLog.warn(TAG, 'closeAllSwipeActions failed: ' + (e as Error).message);
        }
      })
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    }
    .backgroundColor($r('app.color.page_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .titleBar({
      content: { title: { mainTitle: '连接', subTitle: this.titleSub || undefined } },
      style: {
        scrollEffectOpts: { scrollEffectType: ScrollEffectType.GRADIENT_BLUR },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
        },
      },
    })
    .hideBackButton(true)
    .bindSheet($$this.showSheet, this.sheetContent(), {
      height: SheetSize.LARGE,
      // Clean half-modal (design review 2026-10-12): no drag handle and NO
      // built-in `title` — that title renders an opaque uniform bar outside
      // systemMaterial's scope. The embedded HdsNavigation title bar in
      // sheetContent provides the gradient-blur title and doubles as the
      // pull-down-to-dismiss drag zone, so the gesture survives.
      dragBar: false,
      // No built-in close: the embedded HdsNavigation's MODAL title bar renders
      // its own close affordance in the right icon slot (see sheetContent).
      showClose: false,
      // With a system material the material needs transparency to show
      // through; without it (API 23 fallback) keep the opaque page color.
      backgroundColor: this.sheetSystemMaterial ? Color.Transparent : $r('app.color.page_background'),
      systemMaterial: this.sheetSystemMaterial,
      enableOutsideInteractive: false, // 半模态打开时禁止操作底下 UI
      // No onWillDismiss: registering it makes the framework spring the panel
      // back to its detent while waiting for the (async-by-design) confirm
      // callback, then start a SECOND slide-down animation when dismiss() runs
      // — visible as "drag down → release → snap back → slides down again".
      // Letting the built-in dismissal run gives one continuous gesture.
      // Rating prompt fires on HEALTH-sheet close (the act of closing proves
      // the user opened it) — after the close animation, so it never covers
      // the sheet. $$ two-way binding syncs showSheet itself.
      onDisappear: () => {
        if (this.sheetKind === 'info') {
          const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
          if (ctx) {
            RatingPrompt.maybePrompt(ctx, this.infoCameraName);
          }
        }
      }
    })
  }
}

/** One key-value row of the GPS card. Deliberately a page-internal component
 * (restored from v2.4.1): cross-file extraction broke @Prop updates for this
 * per-second-refresh card on-device — see the gpsCard @Builder note. */
@Component
struct GpsRow {
  @Prop label: string = '';
  @Prop value: string = '--';
  build() {
    Row() {
      Text(this.label).fontSize(13).fontColor($r('app.color.text_secondary')).width(64)
      // NOTE: no layoutWeight(1) here on purpose — a layoutWeight'd Text owns the
      // whole remaining row width, so its a11y/检测 bounding box is ~98% empty
      // background. Pixel-based contrast auditors then average background with a
      // few white pixels and report a bogus ratio (1.52) even though the real
      // glyph contrast is ~12–14:1 (white #E6FFFFFF on card #2A2A2A). Content-
      // sized bounds keep the measured box on the glyphs themselves.
      Text(this.value).fontSize(13).fontColor($r('app.color.text_primary'))
    }.width('100%').padding({ top: 2, bottom: 2 })
  }
}
