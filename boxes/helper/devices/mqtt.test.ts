import { afterEach, expect, test } from "bun:test";
import { connectPacket, encodeLength, MqttClient, PacketReader, publishPacket, readPublish } from "./mqtt.ts";
import { FakeBroker } from "./testing.ts";

let broker: FakeBroker | undefined;
const clients: MqttClient[] = [];

afterEach(async () => {
  for (const client of clients.splice(0)) client.close();
  await broker?.stop();
  broker = undefined;
});

async function until(check: () => boolean, timeoutMs = 3_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error("Timed out waiting.");
    await Bun.sleep(10);
  }
}

test("remaining lengths and CONNECT are encoded as MQTT 3.1.1 says", () => {
  expect([...encodeLength(0)]).toEqual([0]);
  expect([...encodeLength(127)]).toEqual([0x7f]);
  expect([...encodeLength(128)]).toEqual([0x80, 0x01]);
  expect([...encodeLength(16_383)]).toEqual([0xff, 0x7f]);
  expect([...encodeLength(2_097_152)]).toEqual([0x80, 0x80, 0x80, 0x01]);
  expect([...connectPacket("c1", 60)]).toEqual([
    0x10, 0x0e, 0x00, 0x04, 0x4d, 0x51, 0x54, 0x54, 0x04, 0x02, 0x00, 0x3c, 0x00, 0x02, 0x63, 0x31,
  ]);
});

test("packets split across reads come out whole, a large one included", () => {
  const payload = "x".repeat(300);
  const bytes = Buffer.concat([publishPacket("a/b", "hi"), publishPacket("c", payload)]);
  const reader = new PacketReader();
  const found = [
    ...reader.push(bytes.subarray(0, 3)),
    ...reader.push(bytes.subarray(3, 9)),
    ...reader.push(bytes.subarray(9)),
  ];
  expect(found.map((p) => readPublish(p))).toEqual([
    { topic: "a/b", payload: Buffer.from("hi") },
    { topic: "c", payload: Buffer.from(payload) },
  ]);
});

test("a client subscribes, publishes, and after a dropped link reconnects and subscribes again", async () => {
  broker = await FakeBroker.start();
  const heard: string[] = [];
  const listener = new MqttClient({
    broker: broker.broker,
    clientId: "listener",
    retryMs: { min: 20, max: 100 },
    message: (topic, payload) => heard.push(`${topic}=${payload.toString()}`),
  });
  const speaker = new MqttClient({
    broker: broker.broker,
    clientId: "speaker",
    retryMs: { min: 20, max: 100 },
    message: () => {},
  });
  clients.push(listener, speaker);
  listener.subscribe("fieldai/x/up");
  listener.start();
  speaker.start();
  await until(() => speaker.connected && broker?.subscribers("fieldai/x/up") === 1);
  expect(speaker.publish("fieldai/x/up", "one")).toBe(true);
  await until(() => heard.length === 1);

  broker.dropAll();
  await until(() => !speaker.connected);
  expect(speaker.publish("fieldai/x/up", "lost")).toBe(false);
  await until(() => speaker.connected && broker?.subscribers("fieldai/x/up") === 1);
  speaker.publish("fieldai/x/up", "two");
  await until(() => heard.length === 2);
  expect(heard).toEqual(["fieldai/x/up=one", "fieldai/x/up=two"]);

  listener.unsubscribe("fieldai/x/up");
  await until(() => broker?.subscribers("fieldai/x/up") === 0);
});
