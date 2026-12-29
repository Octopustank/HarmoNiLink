/**
 * EntryAbility.ets — Main UIAbility for HarmoNiLink
 *
 * Handles:
 *   - Loading pages/MainPage
 *   - Lifecycle logging for debugging
 *
 * Permission requests moved out of startup: they are now requested on
 * first user action (scan / reconnect) via CameraService.requestPermissionsIfNeeded(),
 * so the first-launch system privacy dialog no longer swallows them.
 *
 * [CHECKPOINT] Every lifecycle event is logged via HiLog.
 */

import { AbilityConstant, UIAbility, Want, bundleManager } from '@kit.AbilityKit';
import { appLog } from '../service/AppLog';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { cameraService } from '../service/CameraService';
import { PairedCamera } from '../ble/protocol/NikonPairingEngine';

const TAG = 'HarmoNiLink-EntryAbility';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    appLog.info(TAG, `[CHECKPOINT] EntryAbility.onCreate()`);
    // Initialize the service EARLY (before MainPage renders) so the async
    // prefs.load has time to finish — MainPage then reads the persisted tab
    // index synchronously without flashing the wrong tab.
    cameraService.setContext(this.context);
    this.logAppVersion();
    // Runtime context for the exported diagnostic log: device name the camera
    // knows us by + paired camera names. No pairing credentials (nonce/device)
    // or addresses — only what helps correlate a user report.
    cameraService.whenPrefsReady().then(() => {
      cameraService.getSavedCameras().then((cams: PairedCamera[]) => {
        let names = '';
        for (let i = 0; i < cams.length; i++) {
          if (i > 0) names += ', ';
          names += cams[i].name;
        }
        appLog.setContextLines([
          `controller: ${cameraService.getControllerName()}`,
          `paired cameras (${cams.length}): ${names !== '' ? names : '-'}`
        ]);
      });
    });
  }

  onDestroy(): void {
    appLog.info(TAG, '[CHECKPOINT] EntryAbility.onDestroy()');
    cameraService.flushSlaAll(); // last line of defense against app kill
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    appLog.info(TAG, '[CHECKPOINT] onWindowStageCreate()');

    windowStage.loadContent('pages/MainPage', async (err: BusinessError) => {
      if (err.code) {
        appLog.error(TAG,
          `[CHECKPOINT] loadContent FAILED: code=${err.code} msg=${err.message}`);
        return;
      }
      appLog.info(TAG, '[CHECKPOINT] loadContent OK');
    });
  }

  onWindowStageDestroy(): void {
    appLog.info(TAG, '[CHECKPOINT] onWindowStageDestroy()');
  }

  onForeground(): void {
    appLog.info(TAG, '[CHECKPOINT] onForeground()');
    cameraService.onAppForeground();
  }

  onBackground(): void {
    appLog.info(TAG, '[CHECKPOINT] onBackground()');
    cameraService.onAppBackground();
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    appLog.info(TAG, '[CHECKPOINT] onNewWant()');
  }

  // ==================== Version ====================

  private logAppVersion(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      appLog.info(TAG,
        `══════════════ NiLink v${info.versionName} (${info.versionCode}) ══════════════`);
    } catch (e) {
      appLog.warn(TAG, `[CHECKPOINT] BundleInfo read failed: ${JSON.stringify(e)}`);
    }
  }
}
