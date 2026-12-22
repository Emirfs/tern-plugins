/**
 * Device protocol v1 envelopes, byte for byte as the device firmware and its reference host implementation
 * make them (the protocol is defined by the firmware, not by this repo). The MQTT broker is public and untrusted, so
 * confidentiality, integrity and freshness all come from here: a per-device 32-byte key, AES-256-GCM with a
 * random 96-bit nonce, the MQTT topic as additional data (a message cannot be moved to another device's
 * topic), and inside every body a strictly increasing `seq` (microseconds) and a clock `t` (seconds) that
 * must be within 300 s of the receiver's clock.
 */
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";

/** How far a body's clock `t` may be from the receiver's, in seconds. */
export const MAX_SKEW_S = 300;
/** AES-256-GCM: 32-byte keys, 12-byte nonces, 16-byte tags. */
export const KEY_BYTES = 32;
const NONCE_BYTES = 12;
const TAG_BYTES = 16;

/** Where a device publishes (events, replies). */
export const topicUp = (deviceId: string) => `fieldai/${deviceId}/up`;
/** Where a device listens (requests). */
export const topicDown = (deviceId: string) => `fieldai/${deviceId}/down`;

/** A decrypted body: the message plus `seq` and `t`. */
export type Body = Record<string, unknown> & { seq: number; t: number };

/** Why an envelope was dropped; never says more than that, since anyone on the broker may be asking. */
export class EnvelopeError extends Error {}

/**
 * JSON as Python's `json.dumps(…, separators=(",", ":"))` writes it: compact, DEL and every non-ASCII
 * character as a `\uXXXX` escape (UTF-16 units, so surrogate pairs come out as two escapes, like Python's).
 */
export function pythonJson(value: unknown): string {
  return JSON.stringify(value).replace(
    /[\u007f-\uffff]/g,
    (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`,
  );
}

/** A key from its 64 hex characters, as a `devices.json` and the firmware's provisioning hold it. */
export function parseKey(hex: string): Buffer {
  const clean = hex.trim();
  if (!/^[0-9a-fA-F]{64}$/.test(clean)) throw new EnvelopeError("A device key is 64 hex characters.");
  return Buffer.from(clean, "hex");
}

/**
 * Seals `message` for `topic`: the body is the message with `seq` and `t` added, encrypted with `key`, the
 * topic as additional data. `nonce` is only for tests; it is random otherwise and must never repeat.
 */
export function seal(
  key: Uint8Array,
  topic: string,
  deviceId: string,
  message: Record<string, unknown>,
  stamp: { seq: number; t: number },
  nonce: Uint8Array = randomBytes(NONCE_BYTES),
): string {
  const body = { ...message, seq: stamp.seq, t: stamp.t };
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(Buffer.from(topic, "utf8"));
  const sealed = Buffer.concat([
    cipher.update(Buffer.from(pythonJson(body), "utf8")),
    cipher.final(),
    cipher.getAuthTag(),
  ]);
  return pythonJson({
    v: 1,
    d: deviceId,
    n: Buffer.from(nonce).toString("base64"),
    c: sealed.toString("base64"),
  });
}

/** The device id an envelope claims, read before it is authenticated (to pick the key). */
export function peekDevice(envelope: string): string {
  try {
    const parsed = JSON.parse(envelope) as { d?: unknown };
    if (parsed.d === undefined || parsed.d === null) throw new Error();
    return String(parsed.d);
  } catch {
    throw new EnvelopeError("bad envelope");
  }
}

/** Decrypts and authenticates an envelope; freshness is `ReplayGuard`'s job. */
export function open(key: Uint8Array, topic: string, envelope: string): Body {
  try {
    const parsed = JSON.parse(envelope) as { n?: unknown; c?: unknown };
    if (typeof parsed.n !== "string" || typeof parsed.c !== "string") throw new Error();
    const nonce = Buffer.from(parsed.n, "base64");
    const sealed = Buffer.from(parsed.c, "base64");
    if (nonce.length !== NONCE_BYTES || sealed.length <= TAG_BYTES) throw new Error();
    const decipher = createDecipheriv("aes-256-gcm", key, nonce);
    decipher.setAAD(Buffer.from(topic, "utf8"));
    decipher.setAuthTag(sealed.subarray(sealed.length - TAG_BYTES));
    const plain = Buffer.concat([
      decipher.update(sealed.subarray(0, sealed.length - TAG_BYTES)),
      decipher.final(),
    ]);
    const body = JSON.parse(plain.toString("utf8")) as unknown;
    if (typeof body !== "object" || body === null || Array.isArray(body)) throw new Error();
    return body as Body;
  } catch {
    // Any parse or authentication failure looks the same to the caller (and to whoever sent it).
    throw new EnvelopeError("authentication failed");
  }
}

/**
 * Freshness of one sender's messages: `seq` must grow strictly and `t` must be within `MAX_SKEW_S` of now.
 * One guard per device, like the Python host's.
 */
export class ReplayGuard {
  #lastSeq = 0;

  /** Throws for a stale, future or replayed body; `nowS` is the receiver's clock in seconds. */
  check(body: Record<string, unknown>, nowS: number): void {
    const { seq, t } = body;
    if (!Number.isInteger(seq) || !Number.isInteger(t)) throw new EnvelopeError("missing seq/t");
    if (Math.abs(nowS - (t as number)) > MAX_SKEW_S) throw new EnvelopeError("stale or future message");
    if ((seq as number) <= this.#lastSeq) throw new EnvelopeError("replayed message");
    this.#lastSeq = seq as number;
  }
}

/**
 * Outgoing `seq`: the clock in microseconds, or one more than the last one when the clock did not move on
 * (or went back). `last` is persisted by the caller, so `seq` keeps growing across restarts too; being
 * time-based, it also stays ahead of what another host sent the same board a moment ago.
 */
export class SeqClock {
  #last: number;
  readonly #saved: (seq: number) => void;
  readonly #now: () => number;

  constructor(last: number, saved: (seq: number) => void, now: () => number = Date.now) {
    this.#last = last;
    this.#saved = saved;
    this.#now = now;
  }

  /** The next stamp: `seq` in microseconds, `t` in whole seconds. */
  next(): { seq: number; t: number } {
    const nowMs = this.#now();
    const seq = Math.max(Math.floor(nowMs * 1000), this.#last + 1);
    this.#last = seq;
    this.#saved(seq);
    return { seq, t: Math.floor(nowMs / 1000) };
  }
}
