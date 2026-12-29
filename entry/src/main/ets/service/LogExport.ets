/**
 * LogExport.ets — write the retained AppLog buffer to a user-chosen text file.
 */
import { common } from '@kit.AbilityKit';
import { appLog } from './AppLog';
import { DocumentIO } from './DocumentIO';

const TAG = 'HarmoNiLink-LogExport';

export class LogExport {
  /** Returns the saved file name, or '' when the user cancelled. */
  static async exportLogs(ctx: common.UIAbilityContext): Promise<string> {
    const now = new Date();
    const stamp = `${now.getFullYear()}${pad2(now.getMonth() + 1)}${pad2(now.getDate())}` +
      `-${pad2(now.getHours())}${pad2(now.getMinutes())}${pad2(now.getSeconds())}`;
    const fileName = `HarmoNiLink-log-${stamp}.txt`;
    const saved = await DocumentIO.saveText(ctx, fileName, ['.txt'], appLog.exportText());
    if (saved !== '') {
      appLog.info(TAG, `exported ${appLog.count()} log entries to ${saved}`);
    }
    return saved;
  }
}

function pad2(n: number): string {
  return n.toString().padStart(2, '0');
}
