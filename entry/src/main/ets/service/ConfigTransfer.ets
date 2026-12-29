/**
 * ConfigTransfer.ets — 关于页 配置导出/导入
 *
 * Why: after a reinstall / device migration the OS-level BLE bond and the
 * camera-side pair record still exist — only the APP-side record (paired
 * cameras + the controller name the camera knows us by) is gone. Restoring
 * that record re-enables reconnect without re-pairing.
 *
 * File I/O is asynchronous (picker URIs may live on slow or cloud-backed
 * providers, so blocking the UI thread is not acceptable); imports are read
 * in chunks under a hard 256 KB cap, exports write until every byte lands.
 *
 * Export: DocumentViewPicker save → fileIo write of a MINIMAL snapshot
 * {app, schema, exportedAt, controllerName, cameras[{name,address,
 * addressType,device,nonce}]}. Per-camera controllerName is omitted — the
 * top-level value is canonical (import fills it in).
 *
 * Import overwrite semantics (user-confirmed before applying): replaces the
 * controller name + paired camera list and clears ALL connection-health
 * (SLA) records.
 *
 * Security — the picked file is UNTRUSTED input:
 *  - size cap BEFORE parse (256 KB), JSON.parse in try/catch
 *  - magic + schema version gate
 *  - strict whitelist per field: exact key sets (nothing extra smuggled),
 *    types, length caps, MAC regex, uint32 ranges, no control characters,
 *    no duplicate names, camera-count cap
 *  - ANY violation rejects the WHOLE file — no partial application, no
 *    coercion, no defaults. Error messages are user-readable reasons.
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PairedCamera } from '../ble/protocol/NikonPairingEngine';

const TAG = 'HarmoNiLink-ConfigTransfer';

const MAGIC = 'HarmoNiLink';
const SCHEMA_VERSION = 1;
const MAX_FILE_BYTES = 256 * 1024;
const READ_CHUNK_BYTES = 64 * 1024;
const MAX_CAMERAS = 20;
const MAX_NAME_LEN = 64;
// Must match SUFFIX_CHARS in PreferencesRepository (no 0/O/1/I).
const CONTROLLER_NAME_RE = /^HarmoNiLink-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{4}$/;
const MAC_RE = /^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$/;
// eslint-disable-next-line no-control-regex
const CONTROL_CHAR_RE = /[\u0000-\u001F\u007F]/;

/** Validated import payload. */
export interface ConfigSnapshot {
  controllerName: string;
  cameras: PairedCamera[];
}

/** Raw parsed shapes — every field optional, all guarded by typeof. */
interface RawCamera {
  name?: string;
  address?: string;
  addressType?: number;
  device?: number;
  nonce?: number;
}

interface RawConfig {
  app?: string;
  schema?: number;
  exportedAt?: number;
  controllerName?: string;
  cameras?: RawCamera[];
}

const TOP_LEVEL_KEYS = 'app,cameras,controllerName,exportedAt,schema';
const CAMERA_KEYS = 'address,addressType,device,name,nonce';
const ERR_FILE_TOO_LARGE = '文件过大，不是有效的配置备份';

/** Serialized shapes (ArKTS requires explicit types for object literals). */
interface ExportCamera {
  name: string;
  address: string;
  addressType: number;
  device: number;
  nonce: number;
}
interface ExportSnapshot {
  app: string;
  schema: number;
  exportedAt: number;
  controllerName: string;
  cameras: ExportCamera[];
}

export class ConfigTransfer {
  /** Serialize the current state and let the user save it. Returns the
   *  chosen file name, or '' when the user cancelled. Throws Error with a
   *  user-readable message on real failures. */
  static async exportConfig(
    ctx: common.UIAbilityContext,
    controllerName: string,
    cameras: PairedCamera[]
  ): Promise<string> {
    const now = new Date();
    const stamp = `${now.getFullYear()}${String(now.getMonth() + 1).padStart(2, '0')}${String(now.getDate()).padStart(2, '0')}`;
    const fileName = `HarmoNiLink-config-${stamp}.json`;
    const snapshot: ExportSnapshot = {
      app: MAGIC,
      schema: SCHEMA_VERSION,
      exportedAt: Date.now(),
      controllerName: controllerName,
      cameras: cameras.map((c: PairedCamera): ExportCamera => {
        const row: ExportCamera = {
          name: c.name,
          address: c.address,
          addressType: c.addressType,
          device: c.device,
          nonce: c.nonce
        };
        return row;
      })
    };

    let uri = '';
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      options.fileSuffixChoices = ['.json'];
      const dp = new picker.DocumentViewPicker(ctx);
      const result: Array<string> = await dp.save(options);
      if (!result || result.length === 0) return ''; // user cancelled
      uri = result[0];
    } catch (err) {
      ConfigTransfer.logIoError('export picker fail', err as Error);
      throw new Error('无法打开文件保存窗口');
    }

    const json = JSON.stringify(snapshot, null, 2);
    const encoded = buffer.from(json);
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
      ConfigTransfer.logIoError('export write fail', err as Error);
      throw new Error('写入文件失败，请重试');
    } finally {
      if (file !== null) {
        try {
          await fileIo.close(file);
        } catch (err) {
          ConfigTransfer.logIoError('export close fail', err as Error);
        }
      }
    }
    hilog.info(0x0001, TAG, `exported ${snapshot.cameras.length} camera(s)`);
    return fileName;
  }

  /** Let the user pick a config file and validate it strictly. Resolves null
   *  when the user cancelled. Rejects Error(user-readable Chinese) when the
   *  file is invalid or unreadable. */
  static async importConfig(ctx: common.UIAbilityContext): Promise<ConfigSnapshot | null> {
    let uri = '';
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = ['配置文件|.json'];
      const dp = new picker.DocumentViewPicker(ctx);
      const result: Array<string> = await dp.select(options);
      if (!result || result.length === 0) return null; // user cancelled
      uri = result[0];
    } catch (err) {
      ConfigTransfer.logIoError('import picker fail', err as Error);
      throw new Error('无法打开文件选择窗口');
    }

    const text = await ConfigTransfer.readConfigText(uri);
    return ConfigTransfer.validate(text);
  }

  /** Read the picked URI off the UI thread in bounded chunks. Never trusts a
   *  single read() to return the whole file, and never allocates more than
   *  the 256 KB cap regardless of the file's actual size. */
  private static async readConfigText(uri: string): Promise<string> {
    let file: fileIo.File | null = null;
    const chunks: Uint8Array[] = [];
    let total = 0;
    let tooLarge = false;
    try {
      const opened = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      file = opened;
      let n = 0;
      do {
        const chunk = new ArrayBuffer(READ_CHUNK_BYTES);
        n = await fileIo.read(opened.fd, chunk);
        if (n > 0) {
          if (total + n > MAX_FILE_BYTES) {
            tooLarge = true;
            break;
          }
          chunks.push(new Uint8Array(chunk, 0, n));
          total += n;
        }
      } while (n > 0);
    } catch (err) {
      ConfigTransfer.logIoError('import read fail', err as Error);
      throw new Error('无法读取所选文件');
    } finally {
      if (file !== null) {
        try {
          await fileIo.close(file);
        } catch (err) {
          ConfigTransfer.logIoError('import close fail', err as Error);
        }
      }
    }
    if (tooLarge) {
      throw new Error(ERR_FILE_TOO_LARGE);
    }
    return buffer.concat(chunks, total).toString();
  }

  /** Strict whitelist validation — throws Error(user-readable) on the FIRST
   *  violation; a rejected file is never partially applied. */
  private static validate(input: string): ConfigSnapshot {
    // Tolerate a UTF-8 BOM (e.g. a file re-saved by another editor).
    const text = input.length > 0 && input.charCodeAt(0) === 0xFEFF ? input.substring(1) : input;
    let raw: RawConfig;
    try {
      raw = JSON.parse(text) as RawConfig;
    } catch (e) {
      throw new Error('文件不是有效的 JSON 文本');
    }
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new Error('文件内容不是配置对象');
    }
    // Version gates come first so a future schema's new/renamed fields are
    // reported as an unsupported version, not a structural mismatch.
    if (raw.app !== MAGIC) {
      throw new Error('不是 HarmoNiLink 的配置文件');
    }
    if (raw.schema !== SCHEMA_VERSION) {
      throw new Error('配置版本不受支持，请升级应用后重试');
    }
    // Exact key sets — nothing extra may ride along.
    if (Object.keys(raw).sort().join(',') !== TOP_LEVEL_KEYS) {
      throw new Error('配置结构不匹配（字段缺失或多余）');
    }
    if (typeof raw.exportedAt !== 'number' || !Number.isFinite(raw.exportedAt)) {
      throw new Error('配置时间戳无效');
    }
    const controllerName = raw.controllerName;
    if (typeof controllerName !== 'string' || !CONTROLLER_NAME_RE.test(controllerName)) {
      throw new Error('设备名格式无效');
    }
    if (!Array.isArray(raw.cameras)) {
      throw new Error('相机列表无效');
    }
    if (raw.cameras.length > MAX_CAMERAS) {
      throw new Error(`相机数量超出上限（${MAX_CAMERAS} 台）`);
    }
    const cameras: PairedCamera[] = [];
    const seen = new Set<string>();
    for (let i = 0; i < raw.cameras.length; i++) {
      const c = raw.cameras[i];
      const label = `第 ${i + 1} 台相机`;
      if (!c || typeof c !== 'object' || Array.isArray(c)) {
        throw new Error(`${label}记录无效`);
      }
      if (Object.keys(c).sort().join(',') !== CAMERA_KEYS) {
        throw new Error(`${label}字段不匹配`);
      }
      const name = c.name;
      if (typeof name !== 'string' || name.length === 0 || name.length > MAX_NAME_LEN
        || CONTROL_CHAR_RE.test(name)) {
        throw new Error(`${label}名称无效`);
      }
      if (seen.has(name)) {
        throw new Error('相机名称重复');
      }
      seen.add(name);
      const address = c.address;
      if (typeof address !== 'string' || !MAC_RE.test(address)) {
        throw new Error(`${label}地址无效`);
      }
      const addressType = c.addressType;
      if (typeof addressType !== 'number' || !Number.isInteger(addressType)
        || addressType < 0 || addressType > 255) {
        throw new Error(`${label}地址类型无效`);
      }
      const device = c.device;
      if (typeof device !== 'number' || !Number.isInteger(device)
        || device < 0 || device > 0xFFFFFFFF) {
        throw new Error(`${label}设备号无效`);
      }
      const nonce = c.nonce;
      if (typeof nonce !== 'number' || !Number.isInteger(nonce)
        || nonce < 0 || nonce > 0xFFFFFFFF) {
        throw new Error(`${label}握手数据无效`);
      }
      cameras.push(new PairedCamera(name, address, addressType, device, nonce, controllerName, false));
    }
    return { controllerName: controllerName, cameras: cameras };
  }

  private static logIoError(label: string, err: Error): void {
    const code = (err as BusinessError).code;
    const codePart = code !== undefined ? ` code=${code}` : '';
    hilog.warn(0x0001, TAG, `${label}:${codePart} ${err.message}`);
  }
}
