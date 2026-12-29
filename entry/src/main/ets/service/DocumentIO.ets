/**
 * DocumentIO.ets — picker save + async text write shared by config and log export.
 *
 * Why: both exports need the same save-picker flow and a non-blocking write that
 * loops until every UTF-8 byte lands; keeping it here avoids two copies of the
 * fileIo edge-case handling (short write, close failure, user cancel).
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { appLog } from './AppLog';

const TAG = 'HarmoNiLink-DocumentIO';

export class DocumentIO {
  /** Let the user pick a save location and write text asynchronously.
   *  Returns the suggested file name, or '' when the user cancelled.
   *  Throws Error(user-readable Chinese) on picker/write failures. */
  static async saveText(
    ctx: common.UIAbilityContext,
    fileName: string,
    suffixChoices: string[],
    text: string
  ): Promise<string> {
    let uri = '';
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      options.fileSuffixChoices = suffixChoices;
      const dp = new picker.DocumentViewPicker(ctx);
      const result: Array<string> = await dp.save(options);
      if (!result || result.length === 0) return ''; // user cancelled
      uri = result[0];
    } catch (err) {
      DocumentIO.logError('save picker fail', err as Error);
      throw new Error('无法打开文件保存窗口');
    }

    const encoded = buffer.from(text);
    const bytes = new Uint8Array(encoded.buffer, encoded.byteOffset, encoded.length);
    let file: fileIo.File | null = null;
    try {
      const opened = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      file = opened;
      let written = 0;
      while (written < bytes.length) {
        const remaining = bytes.length - written;
        const chunk = new ArrayBuffer(remaining);
        new Uint8Array(chunk).set(bytes.subarray(written));
        const n = await fileIo.write(opened.fd, chunk);
        if (n <= 0) {
          throw new Error(`short write (${n}/${remaining})`);
        }
        written += n;
      }
    } catch (err) {
      DocumentIO.logError('save write fail', err as Error);
      throw new Error('写入文件失败，请重试');
    } finally {
      if (file !== null) {
        try {
          await fileIo.close(file);
        } catch (err) {
          DocumentIO.logError('save close fail', err as Error);
        }
      }
    }
    return fileName;
  }

  private static logError(label: string, err: Error): void {
    const code = (err as BusinessError).code;
    const codePart = code !== undefined ? ` code=${code}` : '';
    appLog.warn(TAG, `${label}:${codePart} ${err.message}`);
  }
}
