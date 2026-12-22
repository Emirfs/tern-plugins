/**
 * Device cameras on the network: an ESP32-CAM's MJPEG stream or snapshot address on this computer's network,
 * kept under `cameras` in the home's `.box/device.json`
 * (`[{"name": "Bench", "url": "http://192.168.1.60:81/stream", "kind": "stream" | "snapshot"}]`). A snapshot
 * saves one frame (the first whole JPEG of a stream) in the home's `camera/`.
 */
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { errorText, RequestError } from "./errors.ts";
import { type DeviceHomes, slugOf } from "./homes.ts";
import type { CameraFeed } from "./types.ts";

/** How long a snapshot may take, and how much of a stream it reads looking for one frame. */
const SNAPSHOT_MS = 10_000;
const SNAPSHOT_BYTES = 4 * 1024 * 1024;

export interface CameraFeedsDeps {
  homes(): DeviceHomes;
  fetch?: (url: string, init?: RequestInit) => Promise<Response>;
  now?: () => number;
}

/** The first whole JPEG (FF D8 … FF D9) in bytes, or undefined. */
export function firstJpeg(bytes: Uint8Array): Uint8Array | undefined {
  let start = -1;
  for (let i = 0; i + 1 < bytes.length; i++) {
    if (start < 0 && bytes[i] === 0xff && bytes[i + 1] === 0xd8) start = i;
    else if (start >= 0 && bytes[i] === 0xff && bytes[i + 1] === 0xd9) return bytes.slice(start, i + 2);
  }
  return undefined;
}

export class CameraFeeds {
  readonly #fetch: (url: string, init?: RequestInit) => Promise<Response>;
  readonly #now: () => number;

  constructor(private readonly deps: CameraFeedsDeps) {
    this.#fetch = deps.fetch ?? ((url, init) => fetch(url, init));
    this.#now = deps.now ?? Date.now;
  }

  /** The box's cameras; only http and https addresses count. */
  list(deviceId: string): CameraFeed[] {
    return this.deps
      .homes()
      .cameras(deviceId)
      .filter((camera) => /^https?:\/\//i.test(camera.url))
      .map((camera) => ({
        name: camera.name,
        url: camera.url,
        kind: camera.kind === "snapshot" ? "snapshot" : "stream",
      }));
  }

  /** Saves one frame of the camera in the home's `camera/` and returns where. */
  async snapshot(deviceId: string, index: number): Promise<string> {
    const feed = this.list(deviceId)[index];
    if (!feed) throw new RequestError("That camera is not set up on this device.");
    const home = this.deps.homes().need(deviceId);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), SNAPSHOT_MS);
    let jpeg: Uint8Array | undefined;
    try {
      const response = await this.#fetch(feed.url, { signal: controller.signal });
      if (!response.ok || !response.body) throw new RequestError(`The camera answered ${response.status}.`);
      const reader = response.body.getReader();
      let bytes = new Uint8Array(0);
      while (!jpeg && bytes.length < SNAPSHOT_BYTES) {
        const { done, value } = await reader.read();
        if (value) {
          const next = new Uint8Array(bytes.length + value.length);
          next.set(bytes);
          next.set(value, bytes.length);
          bytes = next;
          jpeg = firstJpeg(bytes);
        }
        if (done) break;
      }
      await reader.cancel().catch(() => {});
    } catch (error) {
      if (error instanceof RequestError) throw error;
      throw new RequestError(
        controller.signal.aborted
          ? "The camera sent no picture in 10 seconds."
          : `The camera did not answer: ${errorText(error)}`,
      );
    } finally {
      clearTimeout(timer);
      controller.abort();
    }
    if (!jpeg) throw new RequestError("The camera's answer held no JPEG picture.");
    const stamp = new Date(this.#now()).toISOString().replace(/[:.]/g, "-");
    const path = join(home, "camera", `${stamp}-${slugOf(feed.name) || "camera"}.jpg`);
    mkdirSync(join(home, "camera"), { recursive: true });
    writeFileSync(path, jpeg);
    return path;
  }
}
