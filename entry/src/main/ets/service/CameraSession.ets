/**
 * CameraSession.ets — Per-camera connection session (MULTI-CAMERA)
 *
 * One instance per paired camera; the Hub (CameraService) holds many. Owns
 * what is per-connection: GATT client, handshake, bonding, watchdog, the
 * per-camera reconnect backoff timer, and per-camera state. The Hub owns
 * shared resources — scanner, prefs, pairing engine, satellite subscription,
 * background task, GPS ticker, the reconnect-pool shared scan, the pairing
 * radio mutex, state broadcast — exposed via a hub reference.
 *
 * Ownership model (Phase 3): the Hub's single `owner` is a PAIRING-ONLY
 * mutex (classic bonding needs the radio exclusively). Connection/reconnect
 * operations run on many sessions in parallel and never take it — they only
 * defer to the classic-BONDING phase via isPairingBonding() (a pairing scan /
 * BLE handshake runs in parallel with a connect). This replaces the old
 * 'connection' owner that a sibling's early Ready could release, stranding a
 * straggler's 10s saved-address fallback (P0-1).
 *
 * Scan/discovery discipline (P0-2): sessions never call scanner.stopScan()
 * or stop classic discovery unless they OWN it. Shared reconnect scan is
 * unwatched per-camera (hub.unwatchReconnect); classic discovery is stopped
 * only when this session's own bonding flags are set.
 *
 * Logs carry a per-camera `[name] ` prefix via slog() so multi-camera traces
 * stay attributable.
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { PairedCamera } from '../ble/protocol/NikonPairingEngine';
import { PairingMessage } from '../ble/protocol/PairingMessage';
import { Not1Bitfield, Not1State } from '../ble/protocol/Not1Bitfield';
import { BleClient } from '../ble/BleClient';
import { DiscoveredCamera } from '../ble/BleScanner';
import {
  BleConnected, BleDisconnected, BleServicesDiscovered, BleMtuChanged,
  BlePairIndication, BleNot1Notification, BleWriteDone, BleError, BleEvent
} from '../ble/BleEvent';
import { CameraService } from './CameraService';
import { ConnectionState } from './ConnectionTypes';
import { GpsWriteTarget } from './GpsDispatcher';
import { ClassicBonding, ClassicBondingHost } from './ClassicBonding';
import { SlaSev } from '../data/SlaTracker';

const TAG = 'HarmoNiLink-CameraService';
const DEFAULT_CONTROLLER_NAME: string = 'HarmoNiLink';
// A/B switch for the ConnectionRequest ack experiment.
// true  = read 0x0100 then clear bits 8-11 (test build)
// false = read-only control (no 0x2008 write)
const NOT1_CLEAR_CONNECTION: boolean = false;

// Write UUID prefixes used for failure classification (BleError messages
// embed the full UUID, e.g. "Write 00002007-...: Inner error").
const UUID_PREFIX_GEO = 'Write 00002007';
const UUID_PREFIX_PAIR = 'Write 00002000';
const UUID_PREFIX_ID = 'Write 00002002';
// Generic "operation failed" the camera returns when it is awake but the
// GPS/pairing session is not ready yet — a TRANSIENT rejection, not a dead
// link (observed on every reconnect while the camera side settles).
const ERR_CAMERA_NOT_READY = 2900099;
// One delayed retry for camera-not-ready write rejections (1.5s later).
const CAMERA_NOT_READY_RETRY_MS = 1500;

/**
 * A single camera's connection lifecycle.
 *
 * Owns all per-camera state and logic; delegates shared-resource access to the
 * Hub (CameraService) it was created by. Implements GpsWriteTarget so the
 * Hub's GpsDispatcher can fan TIME/GEO writes out to Ready sessions without
 * importing this class, and ClassicBondingHost so the classic-BT bonding
 * phase (discovery + pairDevice + bond tracking) lives in its own coordinator.
 */
export class CameraSession implements GpsWriteTarget, ClassicBondingHost {
  private hub: CameraService;
  // Classic discovery / bonding coordinator — owns the bonding listeners and
  // the pending-BLE-down wait (P0-2 discipline enforced inside it).
  private bonding: ClassicBonding;

  // ==== Per-camera state (moved out of CameraService) ====

  // Each session owns its own GATT client — per-connection isolation (Phase 1
  // multi-camera). The Hub's scanner/prefs/pairing-engine stay shared.
  private bleClient: BleClient = new BleClient();

  // Per-session connection state (Phase 1: the Hub no longer mirrors a single
  // global _state — each session broadcasts its own, keyed by camera name).
  private state: ConnectionState = ConnectionState.Idle;
  private statusMessage: string = '';

  // Pairing state
  private savedCamera: PairedCamera | null = null;
  private controllerName: string = DEFAULT_CONTROLLER_NAME;
  private currentStage1: PairingMessage | null = null;
  private pairingStep: number = 0; // 0=idle, 1=stage1sent, 2=stage3sent, 3=stage4got, 4=idwritten, 5=bonding, 6=ready
  // Stage 1 read probe: one pair of 0x2008 reads after Ready (4s/10s).
  private not1ReadScheduled: boolean = false;
  private isPairMode: boolean = true; // true=NEW, false=RECONNECT
  private cameraSerial: string = '';
  private cameraName: string = ''; // real camera name (e.g. Z_6_2_<serial> / D5600_<serial>), set during scan

  // Connect watchdog — aborts stalled pairing against unresponsive devices
  private connectTimeoutId: number | null = null;

  // 10s saved-address fallback of the reconnect scan — cancellable so a fast
  // off→on cycle can't leave a stale timer aimed at the new attempt.
  private scanFallbackTimerId: number | null = null;

  // Timestamp of the CURRENT connect() attempt — [TIMING] logs measure the
  // attempt lifecycle from connect() to Ready/failure, so a silently-hanging
  // connect (stale address, unresponsive camera) is attributable by elapsed.
  private attemptStart: number = 0;

  // Pending auto-reconnect timer — dedupes scheduleReconnect() calls
  private reconnectTimerId: number | null = null;
  private reconnectRetries: number = 0; // backoff counter

  // True once a [ROOT] link-death cause (watchdog / write-*) has been logged
  // for the current link. Suppresses the nested "cause=disconnected" marker
  // that the teardown disconnect() emits right after the root cause.
  private linkLostRootMarked: boolean = false;

  // "Camera is waiting for another paired device" hint — one dialog per
  // failure episode (latched; setState(Ready) re-arms it). Replaces the old
  // 60s timestamp throttle, which still let dialogs stack every minute.
  private pairTargetHintLatched: boolean = false;
  // Camera-not-ready (2900099) retry: cache of the last PAIR/ID payload so a
  // single delayed re-write can recover a handshake the camera woke too
  // slowly for. Cleared on disconnect and after the retry fires.
  private pendingPairRetryUuid: string = '';
  private pendingPairRetryPayload: Uint8Array | null = null;
  private pairRetryTimerId: number | null = null;

  constructor(hub: CameraService) {
    this.hub = hub;
    this.bonding = new ClassicBonding(this);
  }

  // ==== ClassicBondingHost (bonding coordinator callbacks) ====

  /** True while this session is in its Bonding state. */
  isInBondingState(): boolean {
    return this.state === ConnectionState.Bonding;
  }

  /** Bond attempt concluded — settle state, persist on success, release the
   * pairing mutex (the full finishBonding flow). */
  onBondingFinished(bonded: boolean, failMessage: string): void {
    this.finishBonding(bonded, failMessage);
  }

  /** Progress line for the UI (no state re-broadcast). */
  onProgressMessage(message: string): void {
    this.statusMessage = message;
  }

  /** Per-session log prefix — with N cameras the log must say WHO did it. */
  private slog(): string {
    return this.cameraName !== '' ? `[${this.cameraName}] ` : '';
  }

  /** Elapsed ms since the current connect() attempt, or -1 if not started. */
  private timingElapsed(): number {
    return this.attemptStart > 0 ? Date.now() - this.attemptStart : -1;
  }

  // ==== Getters / accessors used by the Hub's public API ====

  getSavedCamera(): PairedCamera | null { return this.savedCamera; }
  getPairingStep(): number { return this.pairingStep; }
  getCameraSerial(): string { return this.cameraSerial; }
  getCameraName(): string { return this.cameraName; }
  /** True while this session is a PAIRING-page operation (new camera), not a
   * connection-page reconnect. Used to scope cancelPairing() to pairing only. */
  isPairModeSession(): boolean { return this.isPairMode; }
  getControllerName(): string { return this.controllerName; }
  getState(): ConnectionState { return this.state; }
  getStatusMessage(): string { return this.statusMessage; }

  /** GPS fan-out write outlets — called by the Hub's single GPS ticker. */
  isConnected(): boolean { return this.bleClient.isConnected(); }
  writeTime(payload: Uint8Array): void { this.bleClient.writeTime(payload); }
  writeGeo(payload: Uint8Array): void { this.bleClient.writeGeo(payload); }

  /** Hub cancels a pending reconnect when the camera's keep-alive goes off. */
  cancelReconnectTimer(): void {
    if (this.reconnectTimerId !== null) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = null;
    }
  }

  /** True while a backoff timer is armed — an external reconcile must not
   * bypass it by starting a connect directly. */
  isReconnectScheduled(): boolean {
    return this.reconnectTimerId !== null;
  }

  /** Watchdog cleanup — Hub.setState invokes this on terminal states. */
  clearConnectTimeout(): void {
    if (this.connectTimeoutId !== null) {
      clearTimeout(this.connectTimeoutId);
      this.connectTimeoutId = null;
    }
  }

  // ==================== Connect Flow (Connection Page) ====================

  startReconnect(camera: PairedCamera): boolean {
    // Connection ops don't take the Hub mutex (many may run in parallel) —
    // they only defer to the classic-BONDING phase (radio-exclusive). A pairing
    // scan/handshake runs fine in parallel with a connect.
    if (this.hub.isPairingBonding()) {
      hilog.warn(0x0001, TAG, `${this.slog()}startReconnect deferred — bonding in progress`);
      return false;
    }
    // Re-entry guard: a double-tap would otherwise open two GATT clients and
    // two scan sessions racing each other.
    if (this.state === ConnectionState.Scanning || this.state === ConnectionState.Connecting
      || this.state === ConnectionState.Discovering || this.state === ConnectionState.Pairing) {
      hilog.warn(0x0001, TAG, `${this.slog()}startReconnect ignored — operation already in progress`);
      return false;
    }
    hilog.info(0x0001, TAG,
      `${this.slog()}startReconnect: name='${camera.name}' addr=${camera.address}`);

    this.isPairMode = false;
    this.savedCamera = camera;
    this.controllerName = camera.controllerName;
    // Restore the broadcast name — serial fallback (non-ASCII on D-series
    // bodies) and the UI device-name display both rely on it.
    this.cameraName = camera.name;

    // Register with the Hub's shared reconnect scan (reconnectPool): ONE scan
    // serves all reconnecting cameras, routed back here by manufacturerDevice
    // match — no per-camera scan whose callback would overwrite another's.
    this.setState(ConnectionState.Scanning, `正在搜索 ${camera.name}…`);
    this.hub.watchReconnect(camera, this);

    // Timeout: fall back to the saved address after 10 seconds. This is NOT
    // just a last-ditch fallback — connecting to the (possibly stale) address
    // is a deliberate "poke" that wakes a sleeping camera. Once woken, the
    // camera re-advertises a fresh address that the next scan picks up.
    // The timer has a handle: a fast off→on cycle must not leave the OLD
    // timer armed to fire at the NEW attempt (it would unwatch the fresh
    // watcher and connect to a stale address).
    this.clearScanFallbackTimer();
    this.armScanFallback(camera);
    return true;
  }

  /**
   * Armed 10s after the reconnect scan starts: if no advertisement matched,
   * poke the SAVED address (which may be stale) to wake the camera into
   * re-advertising. Re-arms while the pairing tab owns the radio — dropping
   * the timer here would strand the session in Scanning forever (the scan was
   * already handed to the pairing callback and won't route back).
   */
  private armScanFallback(camera: PairedCamera): void {
    this.scanFallbackTimerId = setTimeout(() => {
      this.scanFallbackTimerId = null;
      if (this.state !== ConnectionState.Scanning) return;
      if (this.hub.isPairingBonding()) {
        this.armScanFallback(camera); // classic bonding holds the radio — retry shortly
        return;
      }
      this.hub.unwatchReconnect(camera.name);
      hilog.info(0x0001, TAG, `${this.slog()}reconnect scan timeout, using saved address`);
      // Saved-address POKE: wake the camera into re-advertising, not a real
      // connect. A stale address hangs silently — give it only 30s, not the
      // full devMatch 60s (its failure is expected, don't make the user wait).
      this.connectToDevice(camera.address, 30000);
    }, 10000);
  }

  private clearScanFallbackTimer(): void {
    if (this.scanFallbackTimerId !== null) {
      clearTimeout(this.scanFallbackTimerId);
      this.scanFallbackTimerId = null;
    }
  }

  /** The Hub routes a shared-scan match back to this session. */
  onReconnectFound(found: DiscoveredCamera, camera: PairedCamera, devMatch: boolean): void {
    if (this.state !== ConnectionState.Scanning) return; // already timed out → fallback path
    this.clearScanFallbackTimer(); // the 10s saved-address poke must not fire anymore
    hilog.info(0x0001, TAG,
      `${this.slog()}reconnect scan found: newAddr=${found.deviceId} savedAddr=${camera.address} devMatch=${devMatch}`);
    const updated = new PairedCamera(
      camera.name, found.deviceId, camera.addressType,
      camera.device, camera.nonce, camera.controllerName,
      camera.keepAlive // preserve the user's connection toggle on address refresh
    );
    this.savedCamera = updated;
    this.hub.prefs.saveCameraSync(updated);
    this.connectToDevice(found.deviceId);
  }

  // ==================== Pair Flow (Pairing Page) ====================

  selectDiscoveredCamera(camera: DiscoveredCamera): void {
    if (this.hub.getOwner() !== 'pairing') {
      hilog.warn(0x0001, TAG, '[OWNER] selectDiscoveredCamera ignored — not pairing owner');
      return;
    }
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] selectDiscoveredCamera: name='${camera.deviceName}' id=${camera.deviceId}`);

    // Stop the PAIRING scan only — never the shared reconnect scan riding the
    // same scanner (direct scanner.stopScan() would off every listener).
    this.hub.stopPairingScanOnly();

    // Check if we have saved data for this camera — if so, proceed with pair mode anyway
    // (ownership is pairing; reconnect flow requires connection ownership)
    const saved = this.hub.prefs.loadSavedCamerasSync();
    const matched = saved.find((c: PairedCamera) => c.name === camera.deviceName);
    if (matched) {
      hilog.info(0x0001, TAG, '[CHECKPOINT] Camera already paired — re-pairing');
    }

    // New camera — pair mode
    this.cameraName = camera.deviceName;
    this.isPairMode = true;
    this.savedCamera = null;
    // Use the per-install controller name ("HarmoNiLink-XXXX") so the camera's
    // paired-device list distinguishes multiple phones running this app.
    // Already-paired cameras keep their saved controllerName on reconnect.
    this.controllerName = this.hub.prefs.getOrCreateControllerName();

    hilog.info(0x0001, TAG,
      `[CHECKPOINT] Trying BLE connect to ${camera.deviceId}`);
    this.connectToDevice(camera.deviceId);
  }

  // ==================== Disconnect ====================

  disconnect(): void {
    hilog.info(0x0001, TAG, `${this.slog()}disconnect() called`);
    this.clearConnectTimeout();
    if (this.pairRetryTimerId !== null) { clearTimeout(this.pairRetryTimerId); this.pairRetryTimerId = null; }
    this.pendingPairRetryUuid = '';
    this.pendingPairRetryPayload = null;
    this.clearScanFallbackTimer();
    // Release ownership ONLY if this session is the pairing holder: connection
    // sessions never take the mutex (many connect in parallel), so releasing
    // on their busy-state would free ANOTHER session's lock.
    const st = this.state;
    if (this.isPairMode && this.hub.getOwner() === 'pairing'
      && (st === ConnectionState.Scanning || st === ConnectionState.Connecting
        || st === ConnectionState.Discovering || st === ConnectionState.Pairing
        || st === ConnectionState.Bonding)) {
      this.hub.releaseOwnership();
    }
    // Cancel any bonding in flight — otherwise a late BONDED event (or the user
    // confirming a pending system dialog) could finish a pairing that was
    // cancelled, producing a ghost "已连接" with no connection. The coordinator
    // stops classic discovery ONLY if it owned it (P0-2).
    this.bonding.abort();
    this.pairingStep = 0;
    this.currentStage1 = null;
    this.cameraSerial = '';
    // Leave the shared reconnect scan: this session is disconnecting, but other
    // sessions may still be waiting on the SAME scan — unwatch only ourselves
    // (a bare scanner.stopScan() would kill their shared scan too).
    this.hub.unwatchReconnect(this.cameraName);
    // Idle BEFORE teardown + BEFORE clearing cameraName — the UI needs the
    // camera name to route the event to the right camera's card, and the stale
    // guard needs state=Idle to swallow the synchronous BleDisconnected.
    this.setState(ConnectionState.Idle, '已断开');
    this.cameraName = '';
    // Reconcile GPS now that THIS session is Idle — keep the ticker running for
    // any remaining Ready camera, stop it (and the background task) otherwise.
    this.hub.refreshGps();
    this.bleClient.disconnect();
  }

  /**
   * User-initiated cancel during pairing (connecting/discovering/pairing/bonding).
   * Fully resets BLE + classic discovery + ownership so the UI returns to idle.
   */
  cancelPairing(): void {
    hilog.info(0x0001, TAG, `${this.slog()}cancelPairing() called`);
    // No scanner.stopScan() here: the pairing scan was already stopped by
    // selectDiscoveredCamera, and a bare stop would kill the shared reconnect
    // scan other sessions are watching (P0-2). disconnect() unwatches us.
    this.bonding.abort();
    this.disconnect();
  }

  // ==================== Private — connection / handshake ====================

  /**
   * @param deviceId BLE address to connect.
   * @param connectTimeoutMs watchdog for THIS connect. Default 60s for a
   *   devMatch/paired connect (a slow-waking camera — D5600 — can take ~30s to
   *   establish the link, then MTU + service discovery). The saved-address
   *   POKE (scan fell back to a possibly-stale address) passes 30s: its whole
   *   point is to wake the camera into re-advertising, not to actually connect
   *   — a stale address hangs silently, so cap that doomed wait shorter.
   */
  private connectToDevice(deviceId: string, connectTimeoutMs: number = 60000): void {
    this.attemptStart = Date.now(); // [TIMING] anchor for this attempt
    this.setState(ConnectionState.Connecting, `正在连接 ${deviceId}…`);
    this.pairingStep = 0;
    this.currentStage1 = null;

    // Watchdog: if the device never responds (non-Nikon device, out of range),
    // abort instead of hanging forever. Cancelled on terminal states.
    this.clearConnectTimeout();
    this.connectTimeoutId = setTimeout(() => {
      const st = this.state;
      if (st === ConnectionState.Ready || st === ConnectionState.Idle
        || st === ConnectionState.Error || st === ConnectionState.Bonding) {
        return; // already settled — nothing to abort
      }
      hilog.warn(0x0001, TAG, `${this.slog()}Connect watchdog fired (${connectTimeoutMs}ms) — aborting stalled connect`);
      hilog.info(0x0001, TAG, `${this.slog()}[TIMING] elapsed=${this.timingElapsed()}ms cause=watchdog`);
      this.linkLostRootMarked = true;
      hilog.warn(0x0001, TAG, `${this.slog()}LINK LOST [ROOT] cause=watchdog`);
      // Leave the shared reconnect scan for its other watchers; classic
      // discovery is only stopped when THIS session owns it (P0-2).
      this.hub.unwatchReconnect(this.cameraName);
      this.bonding.abort();
      // Route through the unified recovery path instead of dying on Error —
      // auto-reconnect keeps trying while the camera is unavailable. Settle
      // BEFORE disconnect() (which synchronously emits BleDisconnected and
      // would clobber the failure reason).
      this.hub.slaOnSignal(this.cameraName, SlaSev.RED); // cannot-connect watchdog
      this.handleLinkLost('连接超时');
      this.bleClient.disconnect();
    }, connectTimeoutMs);

    this.bleClient.connect(deviceId, (event: BleEvent) => {
      this.handleBleEvent(event);
    });
  }

  private handleBleEvent(event: BleEvent): void {
    // === Stale event guard ===
    // Ignore events when this session has no connection in flight or up —
    // stale callbacks from a disconnected gattClient (e.g. after disconnect()).
    // Per-session, NOT ownership-based: a Ready session keeps receiving GPS
    // write confirmations while another tab owns the resource.
    const st = this.state;
    const active = st === ConnectionState.Scanning || st === ConnectionState.Connecting
      || st === ConnectionState.Discovering || st === ConnectionState.Pairing
      || st === ConnectionState.Bonding || st === ConnectionState.Ready;
    if (!active) {
      if (event instanceof BleError) {
        hilog.debug(0x0001, TAG, `[CHECKPOINT] BLE Error (stale, ignored): ${event.message}`);
      }
      return;
    }

    if (event instanceof BleConnected) {
      hilog.info(0x0001, TAG, `${this.slog()}BLE Connected`);
      this.reconnectRetries = 0; // reset backoff on success
      this.linkLostRootMarked = false; // fresh link — clear root-cause marker
      this.not1ReadScheduled = false; // fresh link — arm the Stage 1 read probe
      this.setState(ConnectionState.Discovering, '正在发现服务…');
    } else if (event instanceof BleServicesDiscovered) {
      hilog.info(0x0001, TAG, `${this.slog()}Services Discovered`);
      if (this.pairingStep === 0) {
        this.pairingStep = 1;
        this.bleClient.prepare(() => {
          hilog.info(0x0001, TAG, `${this.slog()}prepare done, beginning handshake`);
          this.setState(ConnectionState.Pairing, '正在进行配对…');
          // Delay to let BLE stack settle after prepare
          setTimeout(() => { this.beginHandshake(); }, 500);
        });
      } else {
        hilog.info(0x0001, TAG, `${this.slog()}ServicesDiscovered ignored (pairingStep=${this.pairingStep})`);
      }
    } else if (event instanceof BleMtuChanged) {
      hilog.info(0x0001, TAG, `${this.slog()}MTU=${event.mtu}`);
    } else if (event instanceof BlePairIndication) {
      this.handlePairIndication(event.data);
    } else if (event instanceof BleNot1Notification) {
      const source: string = event.uuid.toUpperCase() === '00002008-3DD4-4255-8D62-6DC7B9BD5561' ? 'NOT1' : 'NOT2';
      this.handleNot1Notification(event.data, source);
    } else if (event instanceof BleWriteDone) {
      this.handleWriteDone(event.uuid);
    } else if (event instanceof BleDisconnected) {
      hilog.info(0x0001, TAG, `${this.slog()}BLE Disconnected`);
      if (this.state === ConnectionState.Bonding && this.bonding.takePending()) {
        // BLE link fully down — camera should now be classic-discoverable.
        // Bonding path handles the rest; don't route to handleLinkLost.
        hilog.info(0x0001, TAG, `${this.slog()}BLE fully down — starting classic discovery`);
        this.bonding.begin();
        return;
      }
      // Only log the root cause once: when the disconnect comes from the BLE
      // stack itself (camera-side drop / link loss). A disconnect that follows
      // a watchdog kill or write error is a NESTED teardown whose root cause
      // was already logged with a [ROOT] marker — don't re-attribute it.
      if (!this.linkLostRootMarked) {
        hilog.warn(0x0001, TAG, `${this.slog()}LINK LOST cause=disconnected`);
      }
      hilog.info(0x0001, TAG, `${this.slog()}[TIMING] elapsed=${this.timingElapsed()}ms cause=disconnected`);
      // SLA RED: camera-side link loss (same-sev repeats are no-ops, so a
      // nested teardown after a watchdog RED is harmless).
      this.hub.slaOnSignal(this.cameraName, SlaSev.RED);
      this.handleLinkLost();
    } else if (event instanceof BleError) {
      // === Transient camera-not-ready rejection (2900099) ===
      // The camera is awake but its GPS/pairing session hasn't settled; the
      // link itself is alive (TIME keep-alive proves it). One delayed retry
      // of the SAME payload recovers the handshake; a second failure falls
      // through to the normal link-death path.
      if (event.code === ERR_CAMERA_NOT_READY
        && (event.message.startsWith(UUID_PREFIX_PAIR) || event.message.startsWith(UUID_PREFIX_ID))) {
        if (this.pairRetryTimerId === null && this.pendingPairRetryPayload !== null) {
          hilog.warn(0x0001, TAG,
            `${this.slog()}write rejected 2900099 (camera not ready) — retrying in ${CAMERA_NOT_READY_RETRY_MS}ms`);
          this.pairRetryTimerId = setTimeout(() => {
            this.pairRetryTimerId = null;
            const uuid = this.pendingPairRetryUuid;
            const payload = this.pendingPairRetryPayload;
            this.pendingPairRetryUuid = '';
            this.pendingPairRetryPayload = null;
            if (uuid === '' || payload === null) return;
            if (uuid.startsWith(UUID_PREFIX_ID)) {
              this.bleClient.writeId(payload);
            } else {
              this.bleClient.writePairMessage(payload);
            }
          }, CAMERA_NOT_READY_RETRY_MS);
        }
        return; // never a link-death signal
      }
      // === NOT1 (0x2008) ack failure is NOT a dead link ===
      // The ack is a best-effort observation/experiment; a rejected or timed-out
      // 0x2008 write must not tear down a healthy GPS link.
      if (event.message.includes('00002008')) {
        hilog.warn(0x0001, TAG, `${this.slog()}NOT1 ack write failed — link kept: ${event.message}`);
        return;
      }
      // === GEO write rejection is NOT a dead link ===
      // The camera refuses 0x2007 while its GPS session is still waking (the
      // same 2900099-class transient; TIME keep-alive on the same link proves
      // the link is alive). Degrade to a SLA YELLOW (data-quality problem),
      // keep the link, and let the next channel event re-attempt.
      if (event.message.startsWith(UUID_PREFIX_GEO)) {
        hilog.warn(0x0001, TAG, `${this.slog()}GEO write rejected — camera GPS session not ready; link kept`);
        this.hub.slaOnSignal(this.cameraName, SlaSev.YELLOW);
        return;
      }
      hilog.error(0x0001, TAG, `${this.slog()}BLE Error: ${event.message}`);
      // Link-death attribution: three-way split so a slow-waking camera's
      // death can be traced to exactly one cause. The P1 watchdog relaxation
      // (35s -> 60s) may shift it from watchdog to write timeout (3 x 10s) —
      // this split makes that shift visible in logs.
      let cause: string;
      let userReason: string;
      if (event.message.startsWith('Write timeout')) {
        cause = 'write-timeout'; userReason = '写入超时';
      } else if (event.message.startsWith('Write ')) {
        cause = 'write-error'; userReason = '写入失败';
      } else {
        cause = 'ble-error'; userReason = '蓝牙连接错误';
      }
      this.linkLostRootMarked = true;
      hilog.warn(0x0001, TAG, `${this.slog()}LINK LOST [ROOT] cause=${cause}`);
      hilog.info(0x0001, TAG, `${this.slog()}[TIMING] elapsed=${this.timingElapsed()}ms cause=${cause}`);
      // Pair-target hint: reaching Pairing means connect + service discovery
      // both succeeded — a PAIR write failure at that point almost always
      // means the camera is not treating this link as a pairing target (it is
      // waiting for another paired device), not a link problem.
      if (this.state === ConnectionState.Pairing && event.message.startsWith('Write')) {
        this.maybeShowPairTargetHint();
      }
      // Link-loss signal, not a terminal state: tear down and let
      // handleLinkLost decide between auto-reconnect and settling.
      this.hub.unwatchReconnect(this.cameraName);
      this.bonding.abort();
      // handleLinkLost FIRST (settles with the concrete reason), disconnect
      // AFTER — disconnect() synchronously emits BleDisconnected, which would
      // re-enter handleBleEvent and overwrite the failure reason with the
      // generic 连接已断开 message.
      this.hub.slaOnSignal(this.cameraName, SlaSev.RED); // write-fail/timeout/ble-error → link lost
      this.handleLinkLost(userReason);
      this.bleClient.disconnect();
    }
  }

  /** Re-arm the pair-target hint (toggle ON = a fresh user attempt round). */
  resetPairTargetHint(): void {
    this.pairTargetHintLatched = false;
  }

  /**
   * "Camera is waiting for another paired device" hint. Foreground only, and
   * at most once per failure episode: the reconnect loop fails every ~10s and
   * promptAction dialogs stack when dismissed-by-nobody. The latch re-arms on
   * Ready (link restored) or toggle-ON (fresh user attempt) — retries within
   * one attempt stay silent.
   */
  private maybeShowPairTargetHint(): void {
    if (this.pairTargetHintLatched) return;
    // Foreground FIRST, then latch: a background failure must NOT consume the
    // latch, or the first failure after returning to foreground would stay
    // silent (the camera never reaches Ready in this scenario, so only a
    // toggle re-arms it).
    if (!this.hub.isForeground) {
      hilog.info(0x0001, TAG, '[CHECKPOINT] pair-target hint suppressed (background)');
      return;
    }
    this.pairTargetHintLatched = true; // one dialog per episode — Ready resets
    hilog.warn(0x0001, TAG, '[CHECKPOINT] Camera may be waiting for another device — showing hint');
    const ctx = this.hub.getAbilityContext();
    if (!ctx) return;
    window.getLastWindow(ctx).then((win) => {
      win.getUIContext().getPromptAction().showDialog({
        title: '连接提示',
        message: `相机端可能未选择本设备。请在相机【已配对设备】里，将当前设备切换为「${this.controllerName || 'HarmoNiLink'}」后重试。`,
        buttons: [{ text: '知道了', color: '#0A59F7' }]
      }).catch((e: BusinessError) => {
        hilog.warn(0x0001, TAG, `[CHECKPOINT] Hint dialog failed: ${e.message}`);
      });
    }).catch((e: BusinessError) => {
      hilog.warn(0x0001, TAG, `[CHECKPOINT] getLastWindow failed: ${e.message}`);
    });
  }

  // ==================== Handshake Logic ====================

  private beginHandshake(): void {
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] beginHandshake: mode=${this.isPairMode ? 'PAIR' : 'RECONNECT'}`);

    this.currentStage1 = this.hub.pairingEngine.createStage1(
      this.isPairMode ? null : this.savedCamera
    );
    this.advancePairingStep(1);

    const data = this.currentStage1.encode();
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] Sending stage 1: ${this.currentStage1.toString()}`);
    this.pendingPairRetryUuid = UUID_PREFIX_PAIR;
    this.pendingPairRetryPayload = data;
    this.bleClient.writePairMessage(data);
  }

  private handlePairIndication(data: Uint8Array): void {
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] handlePairIndication: step=${this.pairingStep} dataLen=${data.length}`);

    if (data.length !== 17) {
      hilog.warn(0x0001, TAG,
        `[CHECKPOINT] Unexpected PAIR data length: ${data.length} (expected 17)`);
      return;
    }

    const msg = PairingMessage.decode(data);
    hilog.info(0x0001, TAG, `[CHECKPOINT] Decoded: stage=${msg.stage} ${msg.toString()}`);

    if (this.pairingStep === 1 && msg.stage === 0x02) {
      // Received stage 2 — verify and build stage 3
      const stage1 = this.currentStage1;
      if (!stage1) {
        hilog.error(0x0001, TAG, '[CHECKPOINT] No stage1 data! Aborting.');
        return;
      }

      const stage3 = this.hub.pairingEngine.verifyStage2AndBuildStage3(stage1, msg);
      if (!stage3) {
        hilog.error(0x0001, TAG, '[CHECKPOINT] Salt verification FAILED — handshake aborted');
        // SLA RED: handshake failure.
        this.hub.slaOnSignal(this.cameraName, SlaSev.RED);
        // Release ownership + drop BLE before showing Error, otherwise the
        // pairing tab stays stuck owning a live link with no recovery path.
        this.hub.releaseOwnership();
        this.bleClient.disconnect();
        this.pairingStep = 0;
        this.currentStage1 = null;
        this.setState(ConnectionState.Error, '配对失败：安全验证不匹配');
        return;
      }

      hilog.info(0x0001, TAG, `[CHECKPOINT] Sending stage 3: ${stage3.toString()}`);
      this.bleClient.writePairMessage(stage3.encode());
      this.advancePairingStep(2);
    } else if (this.pairingStep === 2 && msg.stage === 0x04) {
      // Received stage 4 — extract serial
      const serial = this.hub.pairingEngine.extractSerial(msg);
      // D-series bodies put binary data in the serial field (D5600 → garbled
      // bytes like 'éKºóû§q'); fall back to the readable BLE broadcast name.
      this.cameraSerial = serial.length > 0 && /^[\x20-\x7E]*$/.test(serial) ? serial : this.cameraName;
      this.advancePairingStep(3);

      hilog.info(0x0001, TAG,
        `[CHECKPOINT] Stage 4 received. Camera serial: '${serial}'. Waiting for NOT1 01 00...`);

      // Fallback: write ID after 3 seconds if no NOT1 notification
      setTimeout(() => {
        if (this.pairingStep === 3) {
          hilog.info(0x0001, TAG, '[CHECKPOINT] No NOT1 after 3s — writing ID anyway');
          this.writeControllerId();
        }
      }, 3000);
    } else {
      hilog.warn(0x0001, TAG,
        `[CHECKPOINT] Unexpected PAIR stage=${msg.stage} at pairing step=${this.pairingStep}`);
    }
  }

  private handleNot1Notification(data: Uint8Array, source: string): void {
    const phase: string = String(this.state);
    const isControlPoint: boolean = source === 'NOT1';
    const state: Not1State | null = isControlPoint ? Not1Bitfield.decode(data) : null;

    // Stage 1: observation only. The pairing branch keeps the legacy
    // byte-for-byte trigger (exactly 01 00 while pairingStep === 3) for both
    // characteristics: NOT1 and NOT2 can both carry the pairing frame.
    // Ready-state frames are decoded and logged, never answered.
    const legacyPairingSuccess: boolean = data.length >= 2 && data[0] === 0x01 && data[1] === 0x00;
    let action: string = 'log-only';
    if (legacyPairingSuccess && this.pairingStep === 3) {
      action = 'legacy-write-id';
    }

    if (!isControlPoint) {
      hilog.info(0x0001, TAG,
        `${this.slog()}[NOT1] source=NOT2 phase=${phase} step=${this.pairingStep} ` +
        `bytes=[${Not1Bitfield.toHex(data)}] len=${data.length} action=${action}`);
    } else if (state === null) {
      hilog.warn(0x0001, TAG,
        `${this.slog()}[NOT1] source=NOT1 phase=${phase} step=${this.pairingStep} ` +
        `bytes=[${Not1Bitfield.toHex(data)}] len=${data.length} action=ignore-short`);
    } else {
      hilog.info(0x0001, TAG,
        `${this.slog()}[NOT1] source=NOT1 phase=${phase} step=${this.pairingStep} raw=${state.rawHex()} ` +
        `time=${state.time} location=${state.location} connection=${state.connection} ` +
        `len=${data.length} action=${action}`);
    }

    if (action === 'legacy-write-id') {
      this.writeControllerId();
    }
  }

  private probeNot1Read(tag: string): void {
    this.bleClient.readNot1((data: Uint8Array | null, code: number) => {
      if (data === null) {
        hilog.warn(0x0001, TAG, `${this.slog()}[NOT1] source=READ tag=${tag} err=${code}`);
        return;
      }
      const state: Not1State | null = Not1Bitfield.decode(data);
      if (state === null) {
        hilog.warn(0x0001, TAG,
          `${this.slog()}[NOT1] source=READ tag=${tag} bytes=[${Not1Bitfield.toHex(data)}] ` +
          `len=${data.length} action=ignore-short`);
        return;
      }
      const willClear: boolean = NOT1_CLEAR_CONNECTION
        && state.connection === 1 && this.state === ConnectionState.Ready;
      const cleared: number = Not1Bitfield.clearConnection(state.raw);
      hilog.info(0x0001, TAG,
        `${this.slog()}[NOT1] source=READ tag=${tag} raw=${state.rawHex()} ` +
        `time=${state.time} location=${state.location} connection=${state.connection} ` +
        `len=${data.length} action=${willClear ? `clear-connection->0x${cleared.toString(16).padStart(4, '0')}` : 'log-only'}`);
      if (willClear) {
        this.bleClient.writeNot1(Not1Bitfield.toBytes(cleared));
      }
    });
  }

  private writeControllerId(): void {
    if (this.pairingStep >= 4) {
      hilog.info(0x0001, TAG, 'writeControllerId: already done, skipping');
      return;
    }
    this.advancePairingStep(4);

    // Write 32-byte ASCII name (zero-padded)
    const nameBytes = new Uint8Array(32);
    for (let i = 0; i < Math.min(this.controllerName.length, 32); i++) {
      nameBytes[i] = this.controllerName.charCodeAt(i);
    }

    hilog.info(0x0001, TAG,
      `[CHECKPOINT] writeControllerId: '${this.controllerName}' (32 bytes, zero-padded)`);
    this.pendingPairRetryUuid = UUID_PREFIX_ID;
    this.pendingPairRetryPayload = nameBytes;
    this.bleClient.writeId(nameBytes);

    // Fallback: proceed to bonding after 3 seconds if no write callback
    setTimeout(() => {
      if (this.pairingStep === 4) {
        hilog.info(0x0001, TAG, '[CHECKPOINT] ID write timeout — proceeding to bonding');
        this.advancePairingStep(5);
        this.checkBondedAndFinish();
      }
    }, 3000);
  }

  private handleWriteDone(uuid: string): void {
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] handleWriteDone: uuid=${uuid} step=${this.pairingStep}`);

    const idUuid = '00002002-3DD4-4255-8D62-6DC7B9BD5561';
    const timeUuid = '00002006-3DD4-4255-8D62-6DC7B9BD5561';
    const geoUuid = '00002007-3DD4-4255-8D62-6DC7B9BD5561';

    if (uuid.toLowerCase() === idUuid.toLowerCase() && this.pairingStep === 4) {
      hilog.info(0x0001, TAG, '[CHECKPOINT] ID write confirmed — proceeding to bonding');
      this.advancePairingStep(5);
      this.checkBondedAndFinish();
    } else if (uuid.toLowerCase() === geoUuid.toLowerCase()) {
      hilog.info(0x0001, TAG, '[CHECKPOINT] GEO write confirmed');
      // SLA GREEN: a confirmed GEO write = healthy downlink.
      this.hub.slaOnDownlink(this.cameraName);
    } else if (uuid.toLowerCase() === timeUuid.toLowerCase()) {
      // SLA activity: a confirmed TIME write (fires regardless of GPS fix — it
      // must NOT restore GREEN, or it would flicker against GEO no-fix).
      this.hub.slaOnActivity(this.cameraName);
    }
  }

  private checkBondedAndFinish(): void {
    hilog.info(0x0001, TAG,
      `[CHECKPOINT] checkBondedAndFinish: mode=${this.isPairMode ? 'PAIR' : 'RECONNECT'}`);

    if (!this.isPairMode) {
      hilog.info(0x0001, TAG, '[CHECKPOINT] Reconnect mode — skipping bonding');
      this.onBonded();
      return;
    }

    // PAIR mode: stage the camera object but DO NOT persist yet — classic
    // bonding may still fail (discovery timeout / user declines the dialog),
    // and a record persisted here would ghost into the Connection page while
    // the Pairing page correctly reports failure. finishBonding(true) persists
    // it only once the bond actually succeeded.
    if (this.currentStage1) {
      const deviceId = this.bleClient.getDeviceId();
      const camera = new PairedCamera(
        this.cameraName || deviceId, deviceId, 1,
        this.currentStage1.device, this.currentStage1.nonce, this.controllerName
      );
      this.savedCamera = camera;
      hilog.info(0x0001, TAG,
        `${this.slog()}Camera staged for save: ${camera.name}`);
    }

    // Disconnect BLE GATT first — camera requires this before classic bonding.
    // Start classic discovery only after the BLE disconnect event lands: the
    // camera becomes classic-discoverable once the BLE link is fully down
    // (D5600 takes ~2.7s to release on Android). A 5s fallback covers a
    // missed event.
    this.setState(ConnectionState.Bonding, '正在通过经典蓝牙搜索相机…');
    hilog.info(0x0001, TAG, '[CHECKPOINT] Disconnecting BLE GATT for classic bonding');
    this.bonding.markPending();
    this.bleClient.disconnect();

    setTimeout(() => {
      if (this.bonding.takePending() && this.state === ConnectionState.Bonding) {
        hilog.warn(0x0001, TAG, '[CHECKPOINT] BLE disconnect event missed — starting discovery anyway');
        this.bonding.begin();
      }
    }, 5000);
  }


  private handleLinkLost(failReason: string = ''): void {
    if (this.state === ConnectionState.Ready) {
      if (this.savedCamera && this.hub.isKeepAlive(this.savedCamera.name)) {
        this.scheduleReconnect(); // sets Idle + refreshes GPS for remaining cameras
      } else {
        // setState BEFORE clearing cameraName (P1-3): the UI routes the Idle
        // event to the right card by name — clearing first broadcasts an empty
        // name and the card stays stuck showing "已连接".
        this.setState(ConnectionState.Idle, '相机已断开，请重新连接');
        this.cameraSerial = '';
        this.cameraName = '';
        this.hub.refreshGps();
      }
      return;
    }
    if (this.state === ConnectionState.Idle || this.state === ConnectionState.Bonding) {
      return;
    }
    // During reconnect/pairing, BLE drop is transient — graceful reset.
    // Keep-connected means keep trying: no attempt cap (backoff itself caps
    // the rate at 60s). Only the user's disconnect()/toggle-off stops it.
    this.pairingStep = 0;
    this.currentStage1 = null;
    if (this.savedCamera && this.hub.isKeepAlive(this.savedCamera.name)) {
      this.scheduleReconnect();
    } else {
      // setState BEFORE releaseOwnership (P0-A): PairingPage keys the failure
      // message off isPairingTabOwner(), which is already false once the mutex
      // is released — the message would fall through to "准备就绪".
      this.setState(ConnectionState.Idle,
        failReason !== '' ? failReason : '连接已断开，请重新连接');
      if (this.isPairMode && this.hub.getOwner() === 'pairing') {
        this.hub.releaseOwnership();
      }
      this.cameraSerial = '';
      this.cameraName = '';
      this.hub.refreshGps();
    }
  }

  private scheduleReconnect(): void {
    if (!this.savedCamera) return;
    // Dedupe: a later schedule replaces any pending one (BleError can arrive
    // multiple times for the same link loss — timeout + late error callback).
    this.cancelReconnectTimer();
    // Exponential backoff: 1s, 2s, 4s, 8s, 16s, 30s...
    const delays = [1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000, 60000, 60000];
    const delay = delays[Math.min(this.reconnectRetries, delays.length - 1)];
    this.reconnectRetries++;
    hilog.info(0x0001, TAG, `${this.slog()}[RECONNECT] attempt ${this.reconnectRetries} in ${delay}ms`);
    this.setState(ConnectionState.Idle, `正在自动重连（第 ${this.reconnectRetries} 次）…`);
    this.hub.refreshGps(); // keep GPS ticking for any remaining Ready camera
    const cam = this.savedCamera;
    this.reconnectTimerId = setTimeout(() => {
      this.reconnectTimerId = null;
      // Reconnect unless classic BONDING holds the radio (a pairing scan or BLE
      // handshake runs in parallel with a connect, so only bonding defers).
      if (cam && this.hub.isKeepAlive(cam.name) && !this.hub.isPairingBonding()) {
        this.startReconnect(cam);
      } else if (cam && this.hub.isKeepAlive(cam.name)) {
        // Bonding holds the radio right now — re-arm at the SAME backoff step
        // (retries was already incremented by this firing; undo it so the
        // schedule below re-computes the same delay). Dropping the attempt
        // here would strand the camera until some unrelated event pokes it.
        this.reconnectRetries--;
        this.scheduleReconnect();
      }
    }, delay);
  }

  /**
   * Keep-alive was turned OFF for this camera (Phase 3 per-camera toggle).
   * Stop any pending auto-reconnect and settle. An in-flight connect attempt
   * is left alone — if it fails, handleLinkLost re-checks the flag and settles.
   */
  onKeepAliveDisabled(): void {
    this.cancelReconnectTimer();
    if (this.savedCamera) this.hub.unwatchReconnect(this.savedCamera.name);
    if (this.reconnectRetries > 0) {
      this.reconnectRetries = 0;
      if (this.state === ConnectionState.Idle) {
        this.setState(ConnectionState.Idle, '连接已断开，请重新连接');
      }
    }
  }

  private finishBonding(bonded: boolean, failMessage: string = ''): void {
    // Teardown of the classic-BT phase (flags + listeners + discovery stop)
    // lives in the coordinator — idempotent, and it only stops discovery it
    // started (P0-2).
    this.bonding.abort();
    if (bonded) {
      // Only a real BONDED marks pairing complete — persist the staged camera
      // NOW (it was staged in checkBondedAndFinish, before the BLE teardown).
      this.pairingStep = 6;
      if (this.isPairMode && this.savedCamera) {
        this.hub.prefs.saveCameraSync(this.savedCamera);
        hilog.info(0x0001, TAG, `${this.slog()}Camera saved: ${this.savedCamera.name}`);
        this.hub.notifyDevicesChanged(); // Pairing page flips this to 已配对
      }
    } else {
      // Bond failed — discard the staged record so nothing ghosts into the
      // Connection page, and keep pairingStep < 6 so PairingPage reports
      // failure instead of a false "配对成功" dialog.
      if (this.isPairMode) {
        this.savedCamera = null;
      }
    }
    // Pairing mode: BLE was disconnected for classic bonding. Set Idle — user must
    // reconnect manually from ConnectionPage. Carry the failure reason so the
    // Pairing page can tell timeout vs. user-decline instead of silent "准备就绪".
    // Connection mode: BLE remains connected. Ready + GPS loop.
    if (this.hub.getOwner() === 'pairing') {
      this.setState(ConnectionState.Idle, bonded ? '' : (failMessage !== '' ? failMessage : '配对失败'));
      this.hub.releaseOwnership(); // after setState so listener sees owner='pairing' for dialog
    } else {
      hilog.info(0x0001, TAG, `${this.slog()}[TIMING] elapsed=${this.timingElapsed()}ms cause=ready`);
      this.attemptStart = 0; // attempt concluded — next disconnect isn't a connect-phase event
      this.setState(ConnectionState.Ready,
        '已连接');
      this.hub.refreshGps();
      // Connection ops hold no Hub mutex — nothing to release here (P0-1).
    }
  }

  private onBonded(): void {
    hilog.info(0x0001, TAG, `${this.slog()}onBonded()`);
    this.pairingStep = 6;

    // RECONNECT mode only — PAIR mode never reaches here (classic bonding is
    // handled by checkBondedAndFinish → finishBonding, which persists the
    // staged camera only on a real BONDED). Reconnects already have saved data.
    if (!this.isPairMode) {
      hilog.info(0x0001, TAG, `${this.slog()}[TIMING] elapsed=${this.timingElapsed()}ms cause=ready`);
      this.attemptStart = 0; // attempt concluded — next disconnect isn't a connect-phase event
      this.setState(ConnectionState.Ready, '已连接');
      this.hub.refreshGps();
      // Connection ops hold no Hub mutex — nothing to release here (P0-1).
    }
  }

  // ==================== State / pairing step ====================

  private setState(state: ConnectionState, message: string): void {
    this.state = state;
    this.statusMessage = message;
    // Reaching Ready ends a "camera waiting for another device" episode —
    // re-arm the pair-target hint so the NEXT switch-away can inform again.
    if (state === ConnectionState.Ready) this.pairTargetHintLatched = false;
    // Stage 1 read probe: notify may not be the only path; read 0x2008 after
    // Ready. Delayed past writeCachedGps (2.5s) to avoid GATT contention.
    if (state === ConnectionState.Ready && !this.not1ReadScheduled) {
      this.not1ReadScheduled = true;
      setTimeout(() => {
        if (this.state === ConnectionState.Ready) this.probeNot1Read('ready+4s');
      }, 4000);
      setTimeout(() => {
        if (this.state === ConnectionState.Ready) this.probeNot1Read('ready+10s');
      }, 10000);
    }
    // Terminal states end the connect watchdog (owned by this session)
    if (state === ConnectionState.Ready || state === ConnectionState.Idle
      || state === ConnectionState.Error || state === ConnectionState.Bonding) {
      this.clearConnectTimeout();
    }
    hilog.info(0x0001, TAG, `[CHECKPOINT] STATE: ${state} — ${message}`);
    this.hub.broadcastSessionState(this.cameraName, state, message);
  }

  private advancePairingStep(step: number): void {
    this.pairingStep = step;
    if (this.state === ConnectionState.Pairing) {
      // Handshake progressed inside the Pairing state — re-broadcast so the
      // pairing tab refreshes its (x/4) display immediately.
      hilog.info(0x0001, TAG, `[CHECKPOINT] pairingStep=${step} (re-broadcast)`);
      this.hub.broadcastSessionState(this.cameraName, this.state, this.statusMessage);
    }
  }
}
