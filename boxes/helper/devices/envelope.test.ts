import { expect, test } from "bun:test";
import { isAllowedCommand, isReadOnlyCommand } from "./commands.ts";
import {
  EnvelopeError,
  open,
  parseKey,
  peekDevice,
  ReplayGuard,
  SeqClock,
  seal,
  topicDown,
  topicUp,
} from "./envelope.ts";

const KEY = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
const DEVICE = "fa-0123abcd";

/**
 * Produced by the reference implementation's `seal` (Python, `cryptography`) with this test key (bytes
 * 0..31), the nonce bytes 100..111 and `now=1767225600.123456`. The same inputs must give the same bytes.
 */
const PYTHON_VECTOR =
  '{"v":1,"d":"fa-0123abcd","n":"ZGVmZ2hpamtsbW5v","c":"MzmqHwmMdKQcATKM+ElIni+mJDCpP6cz84T/ateBzCy202KyfTC3JpOcDFrfeOiGRy6o1hUsHV3KwJ/nhKH5/zi8vW30Zxl27h7PeSC9B9FWSioCl/W89OzFA/JXMTpztEClSFx/ikuFyu64uSEOb5pr4EU6itzpLrAODw=="}';

test("sealing matches the reference implementation byte for byte", () => {
  const nonce = Buffer.from(Array.from({ length: 12 }, (_, i) => 100 + i));
  const envelope = seal(
    KEY,
    topicDown(DEVICE),
    DEVICE,
    { type: "cmd", cmd: "STATUS", id: "r1", note: "Işık ü" },
    { seq: 1767225600123456, t: 1767225600 },
    nonce,
  );
  expect(envelope).toBe(PYTHON_VECTOR);
  expect(open(KEY, topicDown(DEVICE), PYTHON_VECTOR)).toEqual({
    type: "cmd",
    cmd: "STATUS",
    id: "r1",
    note: "Işık ü",
    seq: 1767225600123456,
    t: 1767225600,
  });
  expect(peekDevice(PYTHON_VECTOR)).toBe(DEVICE);
});

test("an envelope opens only with its key, on its topic, unchanged", () => {
  const envelope = seal(KEY, topicUp(DEVICE), DEVICE, { type: "event", event: "online" }, { seq: 5, t: 10 });
  expect(open(KEY, topicUp(DEVICE), envelope)).toMatchObject({
    type: "event",
    event: "online",
    seq: 5,
    t: 10,
  });
  // The topic is authenticated: a message moved to another topic or device does not open.
  expect(() => open(KEY, topicDown(DEVICE), envelope)).toThrow(EnvelopeError);
  expect(() => open(KEY, topicUp("fa-ffffffff"), envelope)).toThrow(EnvelopeError);
  const otherKey = Buffer.alloc(32, 7);
  expect(() => open(otherKey, topicUp(DEVICE), envelope)).toThrow(EnvelopeError);
  const parsed = JSON.parse(envelope) as { c: string };
  const bytes = Buffer.from(parsed.c, "base64");
  bytes[0] = (bytes[0] as number) ^ 1;
  const tampered = JSON.stringify({ ...parsed, c: bytes.toString("base64") });
  expect(() => open(KEY, topicUp(DEVICE), tampered)).toThrow(EnvelopeError);
  expect(() => open(KEY, topicUp(DEVICE), "not json")).toThrow(EnvelopeError);
  expect(() => peekDevice("{}")).toThrow(EnvelopeError);
});

test("the replay guard drops replayed, older, stale, future and unstamped bodies", () => {
  const guard = new ReplayGuard();
  const now = 1_800_000_000;
  guard.check({ seq: 100, t: now }, now);
  expect(() => guard.check({ seq: 100, t: now }, now)).toThrow("replayed");
  expect(() => guard.check({ seq: 99, t: now }, now)).toThrow("replayed");
  expect(() => guard.check({ seq: 101, t: now - 301 }, now)).toThrow("stale");
  expect(() => guard.check({ seq: 101, t: now + 301 }, now)).toThrow("stale");
  expect(() => guard.check({ t: now }, now)).toThrow("missing");
  expect(() => guard.check({ seq: 101.5, t: now }, now)).toThrow("missing");
  guard.check({ seq: 101, t: now - 300 }, now);
});

test("outgoing seq is time-based and strictly increasing, also across a restart", () => {
  let clock = 1_700_000_000_000;
  let saved = 0;
  const first = new SeqClock(
    0,
    (seq) => (saved = seq),
    () => clock,
  );
  expect(first.next()).toEqual({ seq: 1_700_000_000_000_000, t: 1_700_000_000 });
  // The clock did not move, then went back: seq still grows.
  expect(first.next().seq).toBe(1_700_000_000_000_001);
  clock -= 5_000;
  expect(first.next().seq).toBe(1_700_000_000_000_002);
  // A restarted service continues from the persisted value while its clock is behind it.
  const second = new SeqClock(
    saved,
    () => {},
    () => clock,
  );
  expect(second.next().seq).toBe(1_700_000_000_000_003);
  clock += 10_000;
  expect(second.next().seq).toBe(1_700_000_005_000_000);
});

test("keys are 64 hex characters", () => {
  expect(parseKey("00".repeat(32)).length).toBe(32);
  expect(() => parseKey("00".repeat(31))).toThrow(EnvelopeError);
  expect(() => parseKey("zz".repeat(32))).toThrow(EnvelopeError);
});

test("commands follow the firmware's allowed list; only clear reads skip approval", () => {
  for (const cmd of [
    "STATUS",
    "PING 1",
    "STM STATUS",
    "GPIO",
    "GPIO LIST",
    "GPIO READ 5",
    "STM GPIO PORT A",
  ]) {
    expect(isAllowedCommand(cmd)).toBe(true);
    expect(isReadOnlyCommand(cmd)).toBe(true);
  }
  for (const cmd of [
    "GPIO WRITE 5 1",
    "GPIO MODE 5 out",
    "STM GPIO WRITE PA1 1",
    "STM OLED 2 hi",
    "STM RF TX 00",
    "STM RF READ",
    "STM BUS SEND 01",
    "STM BLU ERASE",
  ]) {
    expect(isAllowedCommand(cmd)).toBe(true);
    expect(isReadOnlyCommand(cmd)).toBe(false);
  }
  for (const cmd of ["REBOOT", "status", "STATUS\nGPIO WRITE 1 1", "OTA BEGIN", ""]) {
    expect(isAllowedCommand(cmd)).toBe(false);
    expect(isReadOnlyCommand(cmd)).toBe(false);
  }
});
