/**
 * Test doubles for the device protocol: a tiny MQTT broker on a local TCP port (exact topics, QoS 0) and a
 * fake board that speaks the firmware's side of the envelope. The board's crypto is written here again with
 * `node:crypto`, following the firmware's own `seal`/`open_envelope`
 * rather than reusing `envelope.ts`, so a test that passes proves the two sides agree.
 */
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { createServer, type Server, type Socket } from "node:net";
import {
  type Broker,
  MqttClient,
  PacketReader,
  PacketType,
  packet,
  publishPacket,
  readPublish,
} from "./mqtt.ts";

export class FakeBroker {
  /** Every PUBLISH the broker received, in order. */
  readonly published: { topic: string; payload: string }[] = [];
  readonly #server: Server;
  readonly #clients = new Map<Socket, Set<string>>();
  readonly #sockets = new Set<Socket>();
  #port = 0;

  private constructor() {
    this.#server = createServer((socket) => this.#accept(socket));
  }

  static async start(): Promise<FakeBroker> {
    const broker = new FakeBroker();
    const listening = Promise.withResolvers<void>();
    broker.#server.listen(0, "127.0.0.1", listening.resolve);
    await listening.promise;
    const address = broker.#server.address();
    broker.#port = typeof address === "object" && address ? address.port : 0;
    return broker;
  }

  get broker(): Broker {
    return { host: "127.0.0.1", port: this.#port, tls: false };
  }

  /** How many clients are subscribed to `topic`. */
  subscribers(topic: string): number {
    return [...this.#clients.values()].filter((topics) => topics.has(topic)).length;
  }

  /** Drops every client connection, as a broker restart would. */
  dropAll(): void {
    for (const socket of this.#sockets) socket.destroy();
    this.#sockets.clear();
    this.#clients.clear();
  }

  async stop(): Promise<void> {
    this.dropAll();
    const closed = Promise.withResolvers<void>();
    this.#server.close(() => closed.resolve());
    await closed.promise;
  }

  #accept(socket: Socket): void {
    this.#sockets.add(socket);
    const reader = new PacketReader();
    socket.on("data", (chunk: Buffer) => {
      for (const found of reader.push(chunk)) {
        switch (found.type) {
          case PacketType.connect:
            this.#clients.set(socket, new Set());
            socket.write(packet(0x20, Buffer.from([0, 0])));
            break;
          case PacketType.subscribe: {
            const topicLength = found.body.readUInt16BE(2);
            this.#clients.get(socket)?.add(found.body.subarray(4, 4 + topicLength).toString("utf8"));
            socket.write(packet(0x90, Buffer.concat([found.body.subarray(0, 2), Buffer.from([0])])));
            break;
          }
          case PacketType.unsubscribe: {
            const topicLength = found.body.readUInt16BE(2);
            this.#clients.get(socket)?.delete(found.body.subarray(4, 4 + topicLength).toString("utf8"));
            socket.write(packet(0xb0, found.body.subarray(0, 2)));
            break;
          }
          case PacketType.publish: {
            const { topic, payload } = readPublish(found);
            this.published.push({ topic, payload: payload.toString("utf8") });
            for (const [client, topics] of this.#clients)
              if (topics.has(topic)) client.write(publishPacket(topic, payload));
            break;
          }
          case PacketType.pingreq:
            socket.write(packet(0xd0));
            break;
          case PacketType.disconnect:
            socket.end();
            break;
        }
      }
    });
    const forget = () => {
      this.#clients.delete(socket);
      this.#sockets.delete(socket);
    };
    socket.on("close", forget);
    socket.on("error", forget);
  }
}

/** What the fake board answers to a `cmd`; the default knows STATUS and STM STATUS and echoes the rest. */
export type CommandHandler = (cmd: string) => Record<string, unknown>;

export interface FakeDeviceOptions {
  id: string;
  key: Uint8Array;
  broker: Broker;
  /** The board's clock in milliseconds. */
  now?: () => number;
  command?: CommandHandler;
  /** Answers every request instead (a `FakeFieldBox`); `emit` publishes chunks and events on `up`. */
  handle?: (
    message: Record<string, unknown>,
    emit: (body: Record<string, unknown>) => void,
  ) => Record<string, unknown>;
}

const statusReply =
  (id: string): CommandHandler =>
  (cmd) => {
    if (cmd === "STATUS")
      return { kind: "status", device: "field-ai-esp", version: "0.6.5", device_id: id, wifi: "connected" };
    if (cmd === "STM STATUS") return { kind: "status", device: "field-ai-stm32", oled: true };
    return { ok: true, cmd };
  };

/** A board as the firmware behaves: answers authenticated requests on `down`, sends events on `up`. */
export class FakeDevice {
  /** Every authenticated request, in order. */
  readonly received: Record<string, unknown>[] = [];
  /** Requests it dropped (bad key, stale, replayed). */
  dropped = 0;
  readonly #options: FakeDeviceOptions;
  readonly #client: MqttClient;
  #lastRx = 0;
  #lastTx = 0;
  readonly #connected = Promise.withResolvers<void>();

  constructor(options: FakeDeviceOptions) {
    this.#options = options;
    this.#client = new MqttClient({
      broker: options.broker,
      clientId: `fai-${options.id}-test`,
      retryMs: { min: 50, max: 200 },
      message: (topic, payload) => this.#request(topic, payload.toString("utf8")),
      state: (state) => {
        if (state === "connected") this.#connected.resolve();
      },
    });
    this.#client.subscribe(`fieldai/${options.id}/down`);
  }

  /** Connects to the broker. */
  async start(): Promise<void> {
    this.#client.start();
    await this.#connected.promise;
  }

  /** Publishes an event the way `send_event` does (`online`, `heartbeat`, `usb_host`). */
  event(name: string, fields: Record<string, unknown> = {}): void {
    this.#publish({
      type: "event",
      event: name,
      fw: "0.6.5",
      ssid: "test-wifi",
      rssi: -51,
      ip: "192.168.1.50",
      uptime_ms: 1000,
      ...fields,
    });
  }

  /** Publishes any body sealed with this board's key (tests of replies nobody asked for). */
  publishBody(body: Record<string, unknown>): string {
    return this.#publish(body);
  }

  stop(): void {
    this.#client.close();
  }

  #nowMs(): number {
    return (this.#options.now ?? Date.now)();
  }

  #publish(body: Record<string, unknown>): string {
    const nowUs = Math.floor(this.#nowMs() * 1000);
    const seq = nowUs <= this.#lastTx ? this.#lastTx + 1 : nowUs;
    this.#lastTx = seq;
    const topic = `fieldai/${this.#options.id}/up`;
    const plain = JSON.stringify({ ...body, seq, t: Math.floor(this.#nowMs() / 1000) });
    const nonce = randomBytes(12);
    const cipher = createCipheriv("aes-256-gcm", this.#options.key, nonce);
    cipher.setAAD(Buffer.from(topic));
    const sealed = Buffer.concat([cipher.update(plain, "utf8"), cipher.final(), cipher.getAuthTag()]);
    const envelope = JSON.stringify({
      v: 1,
      d: this.#options.id,
      n: nonce.toString("base64"),
      c: sealed.toString("base64"),
    });
    this.#client.publish(topic, envelope);
    return envelope;
  }

  #request(topic: string, payload: string): void {
    let message: Record<string, unknown>;
    try {
      const envelope = JSON.parse(payload) as { n: string; c: string };
      const nonce = Buffer.from(envelope.n, "base64");
      const sealed = Buffer.from(envelope.c, "base64");
      if (nonce.length !== 12 || sealed.length < 17) throw new Error("short");
      const decipher = createDecipheriv("aes-256-gcm", this.#options.key, nonce);
      decipher.setAAD(Buffer.from(topic));
      decipher.setAuthTag(sealed.subarray(sealed.length - 16));
      const plain = Buffer.concat([
        decipher.update(sealed.subarray(0, sealed.length - 16)),
        decipher.final(),
      ]);
      message = JSON.parse(plain.toString("utf8")) as Record<string, unknown>;
      const seq = Number(message.seq ?? 0);
      const t = Number(message.t ?? 0);
      if (Math.abs(Math.floor(this.#nowMs() / 1000) - t) > 300 || seq <= this.#lastRx)
        throw new Error("stale");
      this.#lastRx = seq;
    } catch {
      this.dropped++;
      return;
    }
    this.received.push(message);
    const reply: Record<string, unknown> = { type: "reply", id: message.id ?? "" };
    if (this.#options.handle) {
      // Like the firmware: the reply leaves first, chunks and events follow.
      let queued: Record<string, unknown>[] | undefined = [];
      reply.data = this.#options.handle(message, (body) => {
        if (queued) queued.push(body);
        else this.#publish(body);
      });
      this.#publish(reply);
      for (const body of queued) this.#publish(body);
      queued = undefined;
      return;
    }
    if (message.type === "cmd")
      reply.data = (this.#options.command ?? statusReply(this.#options.id))(String(message.cmd));
    else if (message.type === "display") reply.data = { ok: true };
    else reply.data = { error: "unknown_type" };
    this.#publish(reply);
  }
}

export { FakeFieldBox, type FakeFieldBoxOptions, fakeStmImage } from "./fake-box.ts";
