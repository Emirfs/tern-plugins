/**
 * A photo from the arm box's camera, as the firmware's host tools fetch it: `cam snap`
 * answers with the frame's size, chunk count and SHA-256, then the board streams `chunk` bodies (base64
 * pieces under the request's id) paced through MQTT. Pieces lost on the way are asked for again with
 * `cam get`; the frame is accepted only when its size and SHA-256 match.
 */
import { createHash } from "node:crypto";
import { CAMERA_RESOLUTIONS } from "./fieldai.ts";
import type { DeviceChannel } from "./link.ts";

export type CameraResolution = (typeof CAMERA_RESOLUTIONS)[number];

export interface SnapshotOptions {
  resolution?: CameraResolution;
  /** JPEG quality 4-63, smaller is better. */
  quality?: number;
  vflip?: boolean;
  hmirror?: boolean;
  /** -2 to 2. */
  brightness?: number;
  timeoutMs?: number;
  /** Silence after which missing chunks are asked for again. */
  quietMs?: number;
  rounds?: number;
}

export interface Snapshot {
  jpeg: Uint8Array;
  width: number;
  height: number;
  size: number;
  sha256: string;
  resendRounds: number;
}

export class CameraError extends Error {}

export async function snapshot(channel: DeviceChannel, options: SnapshotOptions = {}): Promise<Snapshot> {
  const resolution = options.resolution ?? "VGA";
  if (!CAMERA_RESOLUTIONS.includes(resolution))
    throw new CameraError(`Resolution is one of ${CAMERA_RESOLUTIONS.join(", ")}.`);
  const quality = Math.round(options.quality ?? 12);
  if (quality < 4 || quality > 63) throw new CameraError("Quality is 4-63 (smaller is better).");
  const timeoutMs = options.timeoutMs ?? 40_000;
  const quietMs = options.quietMs ?? 1_500;
  const rounds = options.rounds ?? 3;
  const deadline = Date.now() + timeoutMs;
  const parts = new Map<number, Buffer>();
  let progress: (() => void) | undefined;
  const chunk = (body: Record<string, unknown>) => {
    const index = Number(body.i);
    if (!Number.isInteger(index) || typeof body.d !== "string" || parts.has(index)) return;
    parts.set(index, Buffer.from(body.d, "base64"));
    progress?.();
  };
  const message: Record<string, unknown> = { type: "cam", op: "snap", res: resolution, q: quality };
  if (options.vflip !== undefined) message.vflip = options.vflip;
  if (options.hmirror !== undefined) message.hmirror = options.hmirror;
  if (options.brightness !== undefined)
    message.brightness = Math.max(-2, Math.min(2, Math.round(options.brightness)));
  try {
    const meta = await channel.request({ ...message, type: "cam" }, { timeoutMs, chunk });
    if (meta.ok !== true)
      throw new CameraError(`The camera did not take the photo: ${String(meta.error ?? "no reason")}.`);
    const count = Number(meta.chunks);
    const snap = String(meta.snap ?? "");
    let resent = 0;
    for (;;) {
      const missing = [...Array(count).keys()].filter((index) => !parts.has(index));
      if (missing.length === 0) break;
      const left = deadline - Date.now();
      if (left <= 0)
        throw new CameraError(`The photo is incomplete: ${missing.length} of ${count} pieces missing.`);
      const arrived = await new Promise<boolean>((resolve) => {
        const timer = setTimeout(
          () => {
            progress = undefined;
            resolve(false);
          },
          Math.min(quietMs, left),
        );
        progress = () => {
          clearTimeout(timer);
          progress = undefined;
          resolve(true);
        };
      });
      if (arrived) continue;
      if (resent >= rounds)
        throw new CameraError(`${missing.length} of ${count} pieces still missing after ${rounds} resends.`);
      resent++;
      const again = await channel
        .request(
          { type: "cam", op: "get", snap, idx: missing },
          { timeoutMs: Math.max(100, Math.min(10_000, deadline - Date.now())) },
        )
        .catch(() => undefined);
      if (again && again.ok !== true)
        throw new CameraError(`The board refused the resend: ${String(again.error)}.`);
    }
    const jpeg = Buffer.concat([...Array(count).keys()].map((index) => parts.get(index) as Buffer));
    if (jpeg.length !== Number(meta.size))
      throw new CameraError(`Got ${jpeg.length} bytes, the board said ${String(meta.size)}.`);
    const sha256 = createHash("sha256").update(jpeg).digest("hex");
    if (sha256 !== String(meta.sha256 ?? "").toLowerCase())
      throw new CameraError("The photo was damaged on the way (SHA-256).");
    return {
      jpeg,
      width: Number(meta.w ?? 0),
      height: Number(meta.h ?? 0),
      size: jpeg.length,
      sha256,
      resendRounds: resent,
    };
  } finally {
    channel.release?.();
  }
}
