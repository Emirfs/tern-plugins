/**
 * Signed firmware manifests, as the firmware's signing tool makes them and the device firmware checks them:
 * ECDSA P-256 over SHA-256 of a fixed text (`signedText`: target, version, size and SHA-256 hex), the
 * signature DER in base64. A board holds only the public key, so its AES key alone cannot flash it. Also the
 * STM image checks the bootloaders apply, done here before anything is sent.
 */
import { createHash, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";

export interface FirmwareManifest {
  target: string;
  version: string;
  size: number;
  sha256: string;
  sig: string;
}

const SAFE = /^[A-Za-z0-9._+-]{1,32}$/;

export class FirmwareError extends Error {}

export function signedText(manifest: Omit<FirmwareManifest, "sig">): string {
  return `fieldai-fw|${manifest.target}|${manifest.version}|${manifest.size}|${manifest.sha256}`;
}

export function sha256Hex(data: Uint8Array): string {
  return createHash("sha256").update(data).digest("hex");
}

/** Reads a PEM private key (PKCS#8 or SEC1) and refuses anything but P-256. */
export function signingKey(pem: string) {
  let key: ReturnType<typeof createPrivateKey>;
  try {
    key = createPrivateKey(pem);
  } catch {
    throw new FirmwareError("This is not a PEM private key.");
  }
  if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1")
    throw new FirmwareError("The firmware signing key must be an ECDSA P-256 key.");
  return key;
}

/** The public half, as the boards compile it in. */
export function publicPem(privatePem: string): string {
  return createPublicKey(signingKey(privatePem)).export({ type: "spki", format: "pem" }).toString();
}

/** A manifest for `image`, signed like the firmware's signing tool does. */
export function signManifest(
  privatePem: string,
  target: string,
  version: string,
  image: Uint8Array,
): FirmwareManifest {
  if (!SAFE.test(target) || !SAFE.test(version))
    throw new FirmwareError("Target and version are 1-32 letters, digits or . _ + -.");
  const unsigned = { target, version, size: image.length, sha256: sha256Hex(image) };
  const sig = sign("sha256", Buffer.from(signedText(unsigned)), signingKey(privatePem));
  return { ...unsigned, sig: sig.toString("base64") };
}

/** True when `manifest` was signed by the key whose public half is `publicKeyPem`. */
export function verifyManifest(publicKeyPem: string, manifest: FirmwareManifest): boolean {
  try {
    return verify(
      "sha256",
      Buffer.from(signedText(manifest)),
      publicKeyPem,
      Buffer.from(manifest.sig, "base64"),
    );
  } catch {
    return false;
  }
}

/** A manifest read from a `.manifest.json`, checked against its image; throws with what does not match. */
export function parseManifest(value: unknown, image: Uint8Array): FirmwareManifest {
  const m = (typeof value === "object" && value !== null ? value : {}) as Record<string, unknown>;
  if (
    typeof m.target !== "string" ||
    typeof m.version !== "string" ||
    typeof m.size !== "number" ||
    typeof m.sha256 !== "string" ||
    typeof m.sig !== "string"
  )
    throw new FirmwareError("A manifest has target, version, size, sha256 and sig.");
  if (m.size !== image.length)
    throw new FirmwareError(`The manifest is for ${m.size} bytes; the image has ${image.length}.`);
  if (m.sha256.toLowerCase() !== sha256Hex(image))
    throw new FirmwareError("The image's SHA-256 is not the one the manifest signs.");
  return { target: m.target, version: m.version, size: m.size, sha256: m.sha256.toLowerCase(), sig: m.sig };
}

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

/** zlib's CRC-32, as the STM bootloaders check an image. */
export function crc32(data: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of data) crc = (CRC_TABLE[(crc ^ byte) & 0xff] as number) ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

export const crcHex = (data: Uint8Array) => crc32(data).toString(16).padStart(8, "0");

/** Flash layout of the field-box STM32F030 bootloader; the app limits are the STM32F030C8's. */
export const STM_APP_BASE = 0x08002000;
export const STM_APP_MAX = 0xd000;
export const STM_RAM_END = 0x20002000;
export const STM_BOOT_SIZE = 0x2000;

function evenPadded(image: Uint8Array): Uint8Array {
  if (image.length % 2 === 0) return image;
  const out = new Uint8Array(image.length + 1);
  out.set(image);
  out[image.length] = 0xff;
  return out;
}

function vectors(image: Uint8Array): { sp: number; reset: number } {
  const view = new DataView(image.buffer, image.byteOffset, image.byteLength);
  return { sp: view.getUint32(0, true), reset: view.getUint32(4, true) };
}

/** An STM app image as the bootloader accepts it (`check_app_image`): even size, SP in RAM, reset in the app. */
export function checkStmAppImage(
  image: Uint8Array,
  limits: { appMax: number; ramEnd: number } = { appMax: STM_APP_MAX, ramEnd: STM_RAM_END },
): Uint8Array {
  const padded = evenPadded(image);
  if (padded.length < 8 || padded.length > limits.appMax)
    throw new FirmwareError(`An STM app is 8-${limits.appMax} bytes; this one has ${padded.length}.`);
  const { sp, reset } = vectors(padded);
  if (sp < 0x20000200 || sp > limits.ramEnd || sp % 4 !== 0)
    throw new FirmwareError(`Bad initial stack pointer 0x${sp.toString(16)}: not linked for the bootloader?`);
  if ((reset & 1) === 0 || reset < STM_APP_BASE + 8 || reset >= STM_APP_BASE + padded.length)
    throw new FirmwareError(`Bad reset vector 0x${reset.toString(16)}: link the app at 0x08002000.`);
  return padded;
}

/** An STM bootloader image (`check_boot_image`): even size up to 8 KB, linked at 0x08000000. */
export function checkStmBootImage(image: Uint8Array): Uint8Array {
  const padded = evenPadded(image);
  if (padded.length < 8 || padded.length > STM_BOOT_SIZE)
    throw new FirmwareError(`A bootloader is 8-${STM_BOOT_SIZE} bytes; this one has ${padded.length}.`);
  const { sp, reset } = vectors(padded);
  if (sp < 0x20000200 || sp > STM_RAM_END || sp % 4 !== 0)
    throw new FirmwareError(`Bad initial stack pointer 0x${sp.toString(16)}.`);
  if ((reset & 1) === 0 || reset < 0x08000008 || reset >= 0x08000000 + padded.length)
    throw new FirmwareError(`Bad reset vector 0x${reset.toString(16)}: link the bootloader at 0x08000000.`);
  return padded;
}

/** `BL OK ver=2 state=pending seq=3 size=… crc=…` as fields; throws on `BL ERR`. */
export function parseBootInfo(reply: string): Record<string, string | number> {
  if (!reply.startsWith("BL OK ver=")) throw new FirmwareError(reply);
  const out: Record<string, string | number> = {};
  for (const token of reply.slice(6).split(" ")) {
    const [key, value] = token.split("=", 2) as [string, string | undefined];
    if (value === undefined) continue;
    out[key] = key === "state" || key === "crc" || !/^\d+$/.test(value) ? value : Number(value);
  }
  return out;
}
