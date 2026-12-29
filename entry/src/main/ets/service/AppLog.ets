/**
 * AppLog.ets — 应用内统一诊断日志
 *
 * Why: the exported in-app log replaces user telemetry. Every module logs
 * through appLog.*, which mirrors to HiLog (unchanged hdc workflow) and keeps
 * the most recent LOG_RETENTION_LIMIT entries in an in-memory ring buffer for
 * the log sheet and file export. Pages no longer maintain their own log copy,
 * so new features' logs show up automatically without UI string drift.
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { bundleManager } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';

/** Retained entries. The sheet, buffer and exported file share this one cap. */
export const LOG_RETENTION_LIMIT: number = 500;

export enum LogLevel {
  DEBUG = 'D',
  INFO = 'I',
  WARN = 'W',
  ERROR = 'E'
}

export interface LogEntry {
  ts: number;
  level: LogLevel;
  tag: string;
  message: string;
}

const DOMAIN = 0x0001;

export class AppLogStore {
  private entries: LogEntry[] = [];
  private headerLines: string[] = [];
  private contextLines: string[] = [];
  private listeners: Array<() => void> = [];
  private headerReady: boolean = false;

  debug(tag: string, message: string): void {
    // Developer-only: HiLog only, never kept in the user-exportable buffer.
    // Use this for verbose or sensitive details (e.g. pairing nonce/device).
    hilog.debug(DOMAIN, tag, '%{public}s', message);
  }

  info(tag: string, message: string): void {
    this.record(LogLevel.INFO, tag, message);
    hilog.info(DOMAIN, tag, '%{public}s', message);
  }

  warn(tag: string, message: string): void {
    this.record(LogLevel.WARN, tag, message);
    hilog.warn(DOMAIN, tag, '%{public}s', message);
  }

  error(tag: string, message: string): void {
    this.record(LogLevel.ERROR, tag, message);
    hilog.error(DOMAIN, tag, '%{public}s', message);
  }

  /** Runtime context available once prefs are ready (controller name, paired
   *  camera names). Kept separate from the static header so it can be filled
   *  asynchronously after startup. */
  setContextLines(lines: string[]): void {
    this.contextLines = lines.slice();
    this.notify();
  }

  getHeaderLines(): string[] {
    this.ensureHeader();
    const lines: string[] = [];
    for (let i = 0; i < this.headerLines.length; i++) lines.push(this.headerLines[i]);
    for (let i = 0; i < this.contextLines.length; i++) lines.push(this.contextLines[i]);
    return lines;
  }

  count(): number {
    return this.entries.length;
  }

  /** Subscribe to buffer changes. Returns an unsubscribe closure. */
  onChange(listener: () => void): () => void {
    this.listeners.push(listener);
    return () => {
      const idx = this.listeners.indexOf(listener);
      if (idx !== -1) this.listeners.splice(idx, 1);
    };
  }

  /** Header + retained entries, compact time — for the log sheet. */
  formatForUi(): string {
    return this.format(false, false);
  }

  /** Header + retained entries with full date — for the exported file. */
  exportText(): string {
    return this.format(true, true);
  }

  private format(fullDate: boolean, trailingNewline: boolean): string {
    this.ensureHeader();
    const lines: string[] = [];
    for (let i = 0; i < this.headerLines.length; i++) lines.push(this.headerLines[i]);
    for (let i = 0; i < this.contextLines.length; i++) lines.push(this.contextLines[i]);
    if (lines.length > 0) lines.push('');
    for (let i = 0; i < this.entries.length; i++) {
      const e = this.entries[i];
      lines.push(`[${this.fmtTimestamp(e.ts, fullDate)}] ${e.level}/${e.tag} ${e.message}`);
    }
    if (lines.length === 0) return '';
    return lines.join('\n') + (trailingNewline ? '\n' : '');
  }

  private record(level: LogLevel, tag: string, message: string): void {
    this.ensureHeader();
    const entry: LogEntry = { ts: Date.now(), level: level, tag: tag, message: message };
    this.entries.push(entry);
    if (this.entries.length > LOG_RETENTION_LIMIT) {
      this.entries.splice(0, this.entries.length - LOG_RETENTION_LIMIT);
    }
    this.notify();
  }

  private ensureHeader(): void {
    if (this.headerReady) return;
    this.headerReady = true;
    const lines: string[] = [];
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      lines.push(`app: NiLink ${info.versionName} (${info.versionCode})`);
    } catch (e) {
      lines.push('app: NiLink (version unknown)');
    }
    try {
      lines.push(`device: ${deviceInfo.brand} ${deviceInfo.marketName} (${deviceInfo.productModel})`);
      lines.push(`os: ${deviceInfo.osFullName} (API ${deviceInfo.sdkApiVersion})`);
    } catch (e) {
      lines.push('device: unknown');
    }
    lines.push(`session: ${this.fmtTimestamp(Date.now(), true)}`);
    this.headerLines = lines;
  }

  private fmtTimestamp(ts: number, fullDate: boolean): string {
    const d = new Date(ts);
    const clock = `${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}.${pad3(d.getMilliseconds())}`;
    if (!fullDate) return clock;
    return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${clock}`;
  }

  private notify(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i]();
      } catch (e) {
        // A broken UI listener must never break logging.
      }
    }
  }
}

function pad2(n: number): string {
  return n.toString().padStart(2, '0');
}

function pad3(n: number): string {
  return n.toString().padStart(3, '0');
}

export const appLog = new AppLogStore();
