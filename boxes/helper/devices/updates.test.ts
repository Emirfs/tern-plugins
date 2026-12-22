import { expect, test } from "bun:test";
import { generateKeyPairSync } from "node:crypto";
import { snapshot } from "./camera.ts";
import { FakeFieldBox, fakeStmImage } from "./fake-box.ts";
import { BOARDS } from "./fieldai.ts";
import { checkStmAppImage, publicPem, STM_BOOT_SIZE, signManifest } from "./firmware.ts";
import { pushEspFirmware, pushStmApp, UpdateError, updateStmBootloader } from "./updates.ts";

const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const KEY = privateKey.export({ type: "pkcs8", format: "pem" }).toString();
const PUB = publicPem(KEY);
const FAST = {
  pollMs: 5,
  rebootTimeoutMs: 2_000,
  confirmTimeoutMs: 2_000,
  healthTimeoutMs: 500,
  enterPatienceMs: 500,
  wrpTimeoutMs: 1_000,
};

const stmRelease = (version: string, fill: number) => {
  const image = checkStmAppImage(fakeStmImage(3000, 0x08002000, fill));
  return { image, manifest: signManifest(KEY, "stm-mhi", version, image) };
};

async function failure(promise: Promise<unknown>): Promise<UpdateError> {
  try {
    await promise;
  } catch (error) {
    if (error instanceof UpdateError) return error;
    throw error;
  }
  throw new Error("It did not fail.");
}

test("an ESP image goes up in order, the board reboots into it and confirms it", async () => {
  const box = new FakeFieldBox({ board: "mhi", publicKeyPem: PUB });
  const image = new Uint8Array(20_000).map((_, i) => i & 0xff);
  const stages: string[] = [];
  const result = await pushEspFirmware(box, image, signManifest(KEY, "esp", "0.7.0", image), {
    timing: FAST,
    progress: (progress) => stages.push(progress.stage),
  });
  expect(result).toMatchObject({ ok: true, version: "0.7.0" });
  expect(box.espVersion).toBe("0.7.0");
  expect(box.pendingVerify).toBe(false);
  expect(stages).toContain("upload");
  expect(stages).toContain("reboot");
  const data = box.received.filter((message) => message.type === "ota_data");
  expect(data.length).toBe(10);
});

test("a manifest for another target or key is refused before anything is written", async () => {
  const box = new FakeFieldBox({ board: "arm", publicKeyPem: PUB });
  const image = new Uint8Array(5000);
  const wrongTarget = await failure(
    pushEspFirmware(box, image, signManifest(KEY, "esp", "1.0.0", image), { timing: FAST }),
  );
  expect(wrongTarget.message).toContain("wrong_target");
  const { privateKey: other } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const foreign = signManifest(
    other.export({ type: "pkcs8", format: "pem" }).toString(),
    "esp-arm",
    "1.0.0",
    image,
  );
  expect((await failure(pushEspFirmware(box, image, foreign, { timing: FAST }))).message).toContain(
    "bad_signature",
  );
  expect(box.received.some((message) => message.type === "ota_data")).toBe(false);
});

test("a board that rolls back is reported as such", async () => {
  const box = new FakeFieldBox({ board: "mhi", publicKeyPem: PUB, espRollsBack: true });
  const image = new Uint8Array(4096).fill(3);
  const error = await failure(
    pushEspFirmware(box, image, signManifest(KEY, "esp", "0.7.1", image), { timing: FAST }),
  );
  expect(error.stage).toBe("reboot");
  expect(error.message).toContain("rolled back");
  expect(box.espVersion).toBe("0.6.5");
});

test("a cancelled upload aborts the board's session", async () => {
  const box = new FakeFieldBox({ board: "mhi", publicKeyPem: PUB });
  const image = new Uint8Array(40_000);
  const controller = new AbortController();
  const error = await failure(
    pushEspFirmware(box, image, signManifest(KEY, "esp", "0.7.2", image), {
      timing: FAST,
      signal: controller.signal,
      progress: (progress) => {
        if (progress.stage === "upload" && (progress.done ?? 0) > 0) controller.abort();
      },
    }),
  );
  expect(error.message).toBe("Cancelled.");
  expect(box.received.at(-1)?.type).toBe("ota_abort");
});

test("an STM app is flashed through the bridge, health-checked and confirmed", async () => {
  const box = new FakeFieldBox({ board: "mhi", publicKeyPem: PUB, stmVersion: "0.2.9" });
  const result = await pushStmApp(box, BOARDS.mhi, stmRelease("0.3.0", 0x21), { timing: FAST });
  expect(result).toMatchObject({ ok: true, version: "0.3.0", confirmed: true });
  expect(box.stmVersion).toBe("0.3.0");
  const lines = box.received.flatMap((message) =>
    message.op === "lines" ? (message.lines as string[]) : [],
  );
  expect(lines[0]).toBe("BL SYNC");
  expect(lines).toContain("BL CONFIRM");
  expect(lines.filter((line) => line.startsWith("BL W ")).length).toBe(Math.ceil(3000 / 128));
});

test("an unhealthy STM app is replaced by the last good one", async () => {
  const box = new FakeFieldBox({
    board: "mhi",
    publicKeyPem: PUB,
    stmVersion: "0.2.9",
    unhealthyStm: ["0.3.1"],
  });
  const error = await failure(
    pushStmApp(box, BOARDS.mhi, stmRelease("0.3.1", 0x22), { timing: FAST, good: stmRelease("0.2.9", 0x23) }),
  );
  expect(error.stage).toBe("health");
  expect(error.detail).toEqual({ restored: "0.2.9" });
  expect(box.stmVersion).toBe("0.2.9");
});

test("an STM image for another board is refused", async () => {
  const box = new FakeFieldBox({ board: "toshiba", publicKeyPem: PUB });
  const error = await failure(pushStmApp(box, BOARDS.toshiba, stmRelease("0.3.0", 1), { timing: FAST }));
  expect(error.message).toContain("stm-toshiba");
  expect(box.received).toEqual([]);
});

test("a new STM bootloader is backed up, flashed, read back and write protection restored", async () => {
  const box = new FakeFieldBox({ board: "toshiba", publicKeyPem: PUB, bootWrp: true });
  const old = box.bootRegion.slice();
  let backup: Uint8Array | undefined;
  const image = fakeStmImage(5000, 0x08000000, 0x44);
  const result = await updateStmBootloader(box, BOARDS.toshiba, image, {
    timing: FAST,
    sign: (target, version, data) => signManifest(KEY, target, version, data),
    backup: (data) => {
      backup = data;
    },
  });
  expect(result).toMatchObject({ ok: true, changed: true });
  expect(backup).toEqual(old);
  expect(box.bootRegion.subarray(0, 5000)).toEqual(image);
  expect(box.bootRegion.length).toBe(STM_BOOT_SIZE);
  expect(box.bootWrp).toBe(true);
});

test("the same bootloader again changes nothing", async () => {
  const image = fakeStmImage(4096, 0x08000000, 0x55);
  const box = new FakeFieldBox({ board: "mhi", publicKeyPem: PUB, bootImage: image });
  const result = await updateStmBootloader(box, BOARDS.mhi, image, {
    timing: FAST,
    sign: () => {
      throw new Error("Nothing should be signed.");
    },
    backup: () => {},
  });
  expect(result.changed).toBe(false);
});

test("boards without a remote bootloader update are refused", async () => {
  const box = new FakeFieldBox({ board: "lg" });
  const error = await failure(
    updateStmBootloader(box, BOARDS.lg, fakeStmImage(4096, 0x08000000), {
      sign: () => ({}) as never,
      backup: () => {},
    }),
  );
  expect(error.message).toContain("cannot update its STM bootloader");
});

test("a photo arrives in pieces; lost pieces are asked for again and the hash is checked", async () => {
  const box = new FakeFieldBox({ board: "arm", dropChunks: [1, 3] });
  const photo = await snapshot(box, { resolution: "VGA", quality: 10, quietMs: 30 });
  expect(Buffer.from(photo.jpeg).equals(box.frame)).toBe(true);
  expect(photo).toMatchObject({ width: 640, height: 480, resendRounds: 1 });
  const get = box.received.find((message) => message.op === "get");
  expect(get?.idx).toEqual([1, 3]);
});
