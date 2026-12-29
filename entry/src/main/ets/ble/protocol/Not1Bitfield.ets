/**
 * Not1Bitfield.ets — Nikon 0x2008 (LSS_CONTROL_POINT) request bitfield.
 *
 * Wire format: 2-byte little-endian, three 4-bit fields.
 *   bits 0-3   Time request        0=OFF 1=ON
 *   bits 4-7   Location request    0=OFF 1=ON 2=ON_GPS
 *   bits 8-11  Connection request  0=OFF 1=ON
 *
 * Verified against SnapBridge Android 2.13.3:
 *   snapbridge/bleclient/D.java (getShort + masks)
 *   .../lss/datas/BleLssControlPointData.java (enums)
 *
 * Stage 1 is observation-only: decode() feeds the checkpoint log; nothing
 * here writes 0x2008. The ack path (clear a handled field, preserve the
 * others) belongs to Stage 2 and will be added to this module later.
 */

export const NOT1_TIME_OFF: number = 0;
export const NOT1_TIME_ON: number = 1;

export const NOT1_LOCATION_OFF: number = 0;
export const NOT1_LOCATION_ON: number = 1;
export const NOT1_LOCATION_ON_GPS: number = 2;

export const NOT1_CONNECTION_OFF: number = 0;
export const NOT1_CONNECTION_ON: number = 1;

const TIME_MASK: number = 0x000F;
const LOCATION_MASK: number = 0x00F0;
const CONNECTION_MASK: number = 0x0F00;

export class Not1State {
  readonly raw: number;
  readonly time: number;
  readonly location: number;
  readonly connection: number;

  constructor(raw: number, time: number, location: number, connection: number) {
    this.raw = raw;
    this.time = time;
    this.location = location;
    this.connection = connection;
  }

  rawHex(): string {
    return `0x${this.raw.toString(16).padStart(4, '0')}`;
  }
}

export class Not1Bitfield {
  /** Decode the first two bytes; null for a short frame. */
  static decode(data: Uint8Array): Not1State | null {
    if (data.length < 2) {
      return null;
    }
    const raw: number = (data[0] & 0xFF) | ((data[1] & 0xFF) << 8);
    return new Not1State(
      raw,
      raw & TIME_MASK,
      (raw & LOCATION_MASK) >> 4,
      (raw & CONNECTION_MASK) >> 8,
    );
  }

  /** Raw bytes for the rare case where the frame is not exactly 2 bytes. */
  static toHex(data: Uint8Array): string {
    return Array.from(data).map((b: number) => b.toString(16).padStart(2, '0')).join(' ');
  }

  /** Clear the Connection field (bits 8-11), keeping Time/Location. */
  static clearConnection(raw: number): number {
    return (raw & 0xFFFF) & ~CONNECTION_MASK;
  }

  /** Encode a 16-bit raw value as 2-byte little-endian. */
  static toBytes(raw: number): Uint8Array {
    const value = raw & 0xFFFF;
    return new Uint8Array([value & 0xFF, (value >> 8) & 0xFF]);
  }
}
