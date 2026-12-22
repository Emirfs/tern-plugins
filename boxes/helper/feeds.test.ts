import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CameraFeeds, firstJpeg } from "./feeds.ts";
import { DeviceHomes } from "./homes.ts";

const JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 0xff, 0xd9]);
let root: string;
let homes: DeviceHomes;
let feeds: CameraFeeds;
const arm = { id: "fa-arm", label: "Robot kol", aliases: [] };

/** An ESP32-CAM: an MJPEG stream in two chunks, a snapshot address, and one that is down. */
const camera = async (url: string) => {
  if (url.endsWith(":81/stream")) {
    const head = new TextEncoder().encode("--frame\r\nContent-Type: image/jpeg\r\n\r\n");
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array([...head, ...JPEG.slice(0, 4)]));
        controller.enqueue(new Uint8Array([...JPEG.slice(4), ...head]));
      },
    });
    return new Response(body, { headers: { "content-type": "multipart/x-mixed-replace; boundary=frame" } });
  }
  if (url === "http://192.168.1.51/capture")
    return new Response(JPEG, { headers: { "content-type": "image/jpeg" } });
  throw new Error("connect ECONNREFUSED");
};

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "boxes-cameras-"));
  homes = new DeviceHomes({ root });
  homes.ensure(arm);
  feeds = new CameraFeeds({
    homes: () => homes,
    fetch: (url) => camera(url),
    now: () => Date.parse("2026-12-02T12:00:00.000Z"),
  });
  homes.setCameras(arm.id, [
    { name: "Gripper", url: "http://192.168.1.50:81/stream", kind: "stream" },
    { name: "Top", url: "http://192.168.1.51/capture", kind: "snapshot" },
    { name: "Down", url: "http://192.168.1.52/capture" },
    { name: "Disk", url: "file:///etc/passwd", kind: "snapshot" },
  ]);
});
afterEach(() => rmSync(root, { recursive: true, force: true }));

test("the first whole JPEG is found in a stream's bytes", () => {
  expect(firstJpeg(new Uint8Array([9, ...JPEG, 0xff, 0xd8]))).toEqual(JPEG);
  expect(firstJpeg(JPEG.slice(0, 5))).toBeUndefined();
});

test("cameras are read from the home; only network addresses count", () => {
  expect(feeds.list(arm.id).map((feed) => [feed.name, feed.kind])).toEqual([
    ["Gripper", "stream"],
    ["Top", "snapshot"],
    ["Down", "stream"],
  ]);
  expect(feeds.list("fa-none")).toEqual([]);
});

test("a snapshot keeps one frame of a stream or a snapshot address in camera/", async () => {
  const fromStream = await feeds.snapshot(arm.id, 0);
  expect(fromStream).toBe(join(root, "robot-kol", "camera", "2026-12-02T12-00-00-000Z-gripper.jpg"));
  expect(new Uint8Array(readFileSync(fromStream))).toEqual(JPEG);
  await feeds.snapshot(arm.id, 1);
  expect(readdirSync(join(root, "robot-kol", "camera")).sort()).toEqual([
    "2026-12-02T12-00-00-000Z-gripper.jpg",
    "2026-12-02T12-00-00-000Z-top.jpg",
  ]);
  await expect(feeds.snapshot(arm.id, 2)).rejects.toThrow("did not answer");
  await expect(feeds.snapshot(arm.id, 5)).rejects.toThrow("not set up");
});
