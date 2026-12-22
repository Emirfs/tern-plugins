import { afterEach, expect, test } from "bun:test";
import { snapshot } from "./camera.ts";
import { SeqClock } from "./envelope.ts";
import { DeviceLink } from "./link.ts";
import { MqttClient } from "./mqtt.ts";
import { FakeBroker, FakeDevice, FakeFieldBox } from "./testing.ts";

const KEY = Buffer.alloc(32, 3);
const ID = "fa-00000001";

const cleanup: (() => void | Promise<void>)[] = [];
afterEach(async () => {
  for (const step of cleanup.splice(0).reverse()) await step();
});

async function until(check: () => boolean, timeoutMs = 3_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error("Timed out waiting.");
    await Bun.sleep(10);
  }
}

async function setup() {
  const broker = await FakeBroker.start();
  cleanup.push(() => broker.stop());
  const events: { id: string; body: Record<string, unknown> }[] = [];
  const seen: string[] = [];
  const link = new DeviceLink({
    brokers: [broker.broker],
    clock: new SeqClock(0, () => {}),
    retryMs: { min: 20, max: 100 },
    event: (id, body) => events.push({ id, body }),
    seen: (id) => seen.push(id),
  });
  cleanup.push(() => link.close());
  return { broker, link, events, seen };
}

async function device(broker: FakeBroker, key: Uint8Array = KEY) {
  const board = new FakeDevice({ id: ID, key, broker: broker.broker });
  cleanup.push(() => board.stop());
  await board.start();
  return board;
}

test("without devices the link touches no network", async () => {
  const { broker, link } = await setup();
  link.setDevices(new Map());
  expect(link.brokers()).toEqual([]);
  expect(link.connected).toBe(false);
  expect(broker.subscribers(`fieldai/${ID}/up`)).toBe(0);
});

test("events and replies from a board arrive; requests are matched by id", async () => {
  const { broker, link, events, seen } = await setup();
  link.setDevices(new Map([[ID, KEY]]));
  await until(() => link.connected && broker.subscribers(`fieldai/${ID}/up`) === 1);
  const board = await device(broker);
  board.event("online");
  await until(() => events.length === 1);
  expect(events[0]).toMatchObject({ id: ID, body: { type: "event", event: "online", fw: "0.6.5" } });
  expect(seen).toEqual([ID]);

  const [status, stm] = await Promise.all([
    link.request(ID, { type: "cmd", cmd: "STATUS" }),
    link.request(ID, { type: "cmd", cmd: "STM STATUS" }),
  ]);
  expect(status).toMatchObject({ kind: "status", device_id: ID });
  expect(stm).toMatchObject({ device: "field-ai-stm32" });
  expect(board.received.map((m) => m.cmd)).toEqual(["STATUS", "STM STATUS"]);
  // The board saw strictly increasing seq numbers in every request.
  const seqs = board.received.map((m) => m.seq as number);
  expect(seqs[1]).toBeGreaterThan(seqs[0] as number);
});

test("replayed, foreign-key and unasked-for messages are dropped", async () => {
  const { broker, link, events } = await setup();
  link.setDevices(new Map([[ID, KEY]]));
  await until(() => link.connected && broker.subscribers(`fieldai/${ID}/up`) === 1);
  const board = await device(broker);
  const envelope = board.publishBody({ type: "event", event: "heartbeat" });
  await until(() => events.length === 1);

  // The same envelope again, as an attacker on the public broker could send it.
  const replayer = new MqttClient({ broker: broker.broker, clientId: "replayer", message: () => {} });
  cleanup.push(() => replayer.close());
  replayer.start();
  await until(() => replayer.connected);
  replayer.publish(`fieldai/${ID}/up`, envelope);
  // A board with another key claiming the same id.
  const impostor = await device(broker, Buffer.alloc(32, 9));
  impostor.event("online");
  // A reply nobody asked for resolves nothing and is not an event.
  board.publishBody({ type: "reply", id: "nobody", data: { ok: true } });
  // Once the broker routed all of them, a later event proves none of them got through.
  await until(() => broker.published.length === 4);
  board.event("usb_host", { connected: true });
  await until(() => events.length === 2);
  expect(events.map((e) => e.body.event)).toEqual(["heartbeat", "usb_host"]);
});

test("a request to a silent board times out; one without a connection fails at once", async () => {
  const { broker, link } = await setup();
  await expect(link.request(ID, { type: "cmd", cmd: "STATUS" })).rejects.toThrow("Unknown device");
  link.setDevices(new Map([[ID, KEY]]));
  await expect(link.request(ID, { type: "cmd", cmd: "STATUS" })).rejects.toThrow("No MQTT broker");
  await until(() => link.connected && broker.subscribers(`fieldai/${ID}/up`) === 1);
  await expect(link.request(ID, { type: "cmd", cmd: "STATUS" }, 200)).rejects.toThrow("did not answer");
  link.setDevices(new Map());
  expect(link.connected).toBe(false);
});

test("over MQTT a photo's chunks reach its stream, and an OTA's online event its waiter", async () => {
  const { broker, link } = await setup();
  link.setDevices(new Map([[ID, KEY]]));
  await until(() => link.connected && broker.subscribers(`fieldai/${ID}/up`) === 1);
  const box = new FakeFieldBox({ board: "arm", dropChunks: [2] });
  const board = new FakeDevice({
    id: ID,
    key: KEY,
    broker: broker.broker,
    handle: (m, emit) => box.handle(m, emit),
  });
  cleanup.push(() => board.stop());
  await board.start();
  const photo = await snapshot(link.channel(ID), { quietMs: 100 });
  expect(Buffer.from(photo.jpeg).equals(box.frame)).toBe(true);
  expect(photo.resendRounds).toBe(1);

  const channel = link.channel(ID);
  const online = channel.nextEvent((body) => body.event === "online", 2_000);
  board.event("heartbeat");
  board.event("online", { fw: "0.7.0" });
  expect(await online).toMatchObject({ event: "online", fw: "0.7.0" });
  await expect(channel.nextEvent(() => false, 50)).rejects.toThrow("no such event");
});
