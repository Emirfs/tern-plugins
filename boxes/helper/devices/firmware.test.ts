import { expect, test } from "bun:test";
import { generateKeyPairSync } from "node:crypto";
import { fakeStmImage } from "./fake-box.ts";
import {
  checkStmAppImage,
  checkStmBootImage,
  crcHex,
  parseBootInfo,
  parseManifest,
  publicPem,
  sha256Hex,
  signedText,
  signManifest,
  verifyManifest,
} from "./firmware.ts";

const pair = () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  return privateKey.export({ type: "pkcs8", format: "pem" }).toString();
};

test("the signed text is the signing tool's", () => {
  expect(signedText({ target: "esp", version: "0.6.5", size: 1234, sha256: "ab" })).toBe(
    "fieldai-fw|esp|0.6.5|1234|ab",
  );
});

test("a manifest signs and verifies with the key's public half; any change breaks it", () => {
  const pem = pair();
  const image = new Uint8Array(3000).fill(7);
  const manifest = signManifest(pem, "stm-mhi", "0.3.0", image);
  expect(manifest).toMatchObject({
    target: "stm-mhi",
    version: "0.3.0",
    size: 3000,
    sha256: sha256Hex(image),
  });
  const pub = publicPem(pem);
  expect(verifyManifest(pub, manifest)).toBe(true);
  expect(verifyManifest(pub, { ...manifest, version: "0.3.1" })).toBe(false);
  expect(verifyManifest(publicPem(pair()), manifest)).toBe(false);
  expect(() => signManifest(pem, "esp", "bad version!", image)).toThrow();
});

test("only P-256 keys sign", () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "secp384r1" });
  const pem = privateKey.export({ type: "pkcs8", format: "pem" }).toString();
  expect(() => signManifest(pem, "esp", "1.0.0", new Uint8Array(10))).toThrow("P-256");
  expect(() => signManifest("not a key", "esp", "1.0.0", new Uint8Array(10))).toThrow("PEM");
});

test("a manifest file must match its image", () => {
  const pem = pair();
  const image = new Uint8Array(100).fill(1);
  const manifest = signManifest(pem, "esp", "1.0.0", image);
  expect(parseManifest(JSON.parse(JSON.stringify(manifest)), image)).toEqual(manifest);
  expect(() => parseManifest(manifest, new Uint8Array(99))).toThrow("100 bytes");
  expect(() => parseManifest(manifest, new Uint8Array(100))).toThrow("SHA-256");
  expect(() => parseManifest({ target: "esp" }, image)).toThrow("sig");
});

test("CRC-32 is zlib's", () => {
  expect(crcHex(new TextEncoder().encode("123456789"))).toBe("cbf43926");
  expect(crcHex(new Uint8Array())).toBe("00000000");
});

test("STM images are checked like the bootloaders do", () => {
  const app = fakeStmImage(1001, 0x08002000);
  expect(checkStmAppImage(app).length).toBe(1002);
  expect(() => checkStmAppImage(fakeStmImage(1000, 0x08000000))).toThrow("reset vector");
  expect(() => checkStmAppImage(new Uint8Array(1000))).toThrow("stack pointer");
  expect(checkStmBootImage(fakeStmImage(4096, 0x08000000)).length).toBe(4096);
  expect(() => checkStmBootImage(fakeStmImage(9000, 0x08000000))).toThrow("8-8192");
});

test("bootloader info lines parse like stm_boot.parse_info", () => {
  expect(parseBootInfo("BL OK ver=2 state=pending seq=3 size=4096 crc=00ab12cd")).toEqual({
    ver: 2,
    state: "pending",
    seq: 3,
    size: 4096,
    crc: "00ab12cd",
  });
  expect(() => parseBootInfo("BL ERR crc")).toThrow("BL ERR crc");
});
