/**
 * A minimal MQTT 3.1.1 client: what the device protocol needs and nothing else. CONNECT with a clean session,
 * SUBSCRIBE/UNSUBSCRIBE and PUBLISH at QoS 0, PINGREQ every half keepalive, over TLS (the public brokers) or
 * plain TCP (the tests' fake broker). It keeps its connection by itself: when the link drops it reconnects
 * with a doubling backoff and subscribes again. Like the reference host's client, it needs no library.
 */
import { connect as connectTcp, type Socket } from "node:net";
import { connect as connectTls } from "node:tls";

/** Packet types (the high nibble of the first byte). */
export const PacketType = {
  connect: 1,
  connack: 2,
  publish: 3,
  subscribe: 8,
  suback: 9,
  unsubscribe: 10,
  unsuback: 11,
  pingreq: 12,
  pingresp: 13,
  disconnect: 14,
} as const;

export interface Packet {
  type: number;
  /** The low nibble of the first byte (PUBLISH: dup, QoS, retain). */
  flags: number;
  body: Buffer;
}

/** MQTT's "remaining length": 7 bits per byte, low bits first, high bit set while more follow. */
export function encodeLength(length: number): Buffer {
  const bytes: number[] = [];
  let left = length;
  do {
    let byte = left % 128;
    left = Math.floor(left / 128);
    if (left > 0) byte |= 0x80;
    bytes.push(byte);
  } while (left > 0);
  return Buffer.from(bytes);
}

/** A UTF-8 string with its 16-bit length in front. */
export function encodeString(text: string): Buffer {
  const bytes = Buffer.from(text, "utf8");
  const length = Buffer.alloc(2);
  length.writeUInt16BE(bytes.length);
  return Buffer.concat([length, bytes]);
}

export function packet(header: number, body: Buffer = Buffer.alloc(0)): Buffer {
  return Buffer.concat([Buffer.from([header]), encodeLength(body.length), body]);
}

const u16 = (value: number) => {
  const bytes = Buffer.alloc(2);
  bytes.writeUInt16BE(value);
  return bytes;
};

export function connectPacket(clientId: string, keepaliveSeconds: number): Buffer {
  // Protocol "MQTT", level 4 (3.1.1), flags: clean session only (no will, no user name or password).
  return packet(
    0x10,
    Buffer.concat([
      encodeString("MQTT"),
      Buffer.from([4, 0x02]),
      u16(keepaliveSeconds),
      encodeString(clientId),
    ]),
  );
}

export function subscribePacket(packetId: number, topic: string): Buffer {
  return packet(0x82, Buffer.concat([u16(packetId), encodeString(topic), Buffer.from([0])]));
}

export function unsubscribePacket(packetId: number, topic: string): Buffer {
  return packet(0xa2, Buffer.concat([u16(packetId), encodeString(topic)]));
}

export function publishPacket(topic: string, payload: Buffer | string): Buffer {
  return packet(0x30, Buffer.concat([encodeString(topic), Buffer.from(payload)]));
}

/** A PUBLISH packet's topic and payload; a QoS 1 or 2 packet's id is skipped. */
export function readPublish(found: Packet): { topic: string; payload: Buffer } {
  const length = found.body.readUInt16BE(0);
  const topic = found.body.subarray(2, 2 + length).toString("utf8");
  const qos = (found.flags >> 1) & 3;
  return { topic, payload: found.body.subarray(2 + length + (qos > 0 ? 2 : 0)) };
}

/** Cuts a byte stream into packets; `push` returns the ones completed by the new bytes. */
export class PacketReader {
  #buffer: Buffer = Buffer.alloc(0);
  /** Largest packet accepted: a device message is a few kilobytes; anything far larger is not ours. */
  readonly #maxBytes: number;

  constructor(maxBytes = 1024 * 1024) {
    this.#maxBytes = maxBytes;
  }

  push(chunk: Buffer): Packet[] {
    this.#buffer = this.#buffer.length === 0 ? chunk : Buffer.concat([this.#buffer, chunk]);
    const packets: Packet[] = [];
    for (;;) {
      if (this.#buffer.length < 2) return packets;
      let length = 0;
      let multiplier = 1;
      let index = 1;
      let complete = false;
      while (index < this.#buffer.length && index <= 4) {
        const byte = this.#buffer[index] as number;
        length += (byte & 0x7f) * multiplier;
        multiplier *= 128;
        index++;
        if ((byte & 0x80) === 0) {
          complete = true;
          break;
        }
      }
      if (!complete) {
        if (index > 4) throw new Error("Malformed MQTT length.");
        return packets;
      }
      if (length > this.#maxBytes) throw new Error("MQTT packet too large.");
      if (this.#buffer.length < index + length) return packets;
      const first = this.#buffer[0] as number;
      packets.push({
        type: first >> 4,
        flags: first & 0x0f,
        body: this.#buffer.subarray(index, index + length),
      });
      this.#buffer = this.#buffer.subarray(index + length);
    }
  }
}

export interface Broker {
  host: string;
  port: number;
  /** TLS with the system's certificate check; off only for a local test broker. */
  tls: boolean;
}

export type MqttState = "connecting" | "connected" | "closed";

export interface MqttOptions {
  broker: Broker;
  clientId: string;
  keepaliveSeconds?: number;
  connectTimeoutMs?: number;
  /** Backoff between connection attempts. */
  retryMs?: { min: number; max: number };
  message(topic: string, payload: Buffer): void;
  state?(state: MqttState, error?: string): void;
}

const DEFAULT_KEEPALIVE_S = 60;
const DEFAULT_CONNECT_TIMEOUT_MS = 15_000;

/** One broker connection that stays up: reconnects with backoff and resubscribes until `close`. */
export class MqttClient {
  readonly #options: MqttOptions;
  readonly #topics = new Set<string>();
  #socket: Socket | undefined;
  #connected = false;
  #closed = false;
  #packetId = 0;
  #delay: number;
  #retry: ReturnType<typeof setTimeout> | undefined;
  #ping: ReturnType<typeof setInterval> | undefined;
  #lastHeard = 0;

  constructor(options: MqttOptions) {
    this.#options = options;
    this.#delay = options.retryMs?.min ?? 1_000;
  }

  get connected(): boolean {
    return this.#connected;
  }

  get broker(): Broker {
    return this.#options.broker;
  }

  start(): void {
    if (this.#socket || this.#retry || this.#closed) return;
    this.#open();
  }

  /** Subscribes now when connected, and again after every reconnect. */
  subscribe(topic: string): void {
    if (this.#topics.has(topic)) return;
    this.#topics.add(topic);
    if (this.#connected) this.#write(subscribePacket(this.#nextId(), topic));
  }

  unsubscribe(topic: string): void {
    if (!this.#topics.delete(topic)) return;
    if (this.#connected) this.#write(unsubscribePacket(this.#nextId(), topic));
  }

  /** QoS 0: false when there is no connection to send it on. */
  publish(topic: string, payload: string): boolean {
    if (!this.#connected) return false;
    return this.#write(publishPacket(topic, payload));
  }

  close(): void {
    this.#closed = true;
    clearTimeout(this.#retry);
    this.#retry = undefined;
    const socket = this.#socket;
    if (socket && this.#connected) socket.write(packet(0xe0));
    this.#drop();
    socket?.end();
    this.#options.state?.("closed");
  }

  #nextId(): number {
    this.#packetId = (this.#packetId % 65535) + 1;
    return this.#packetId;
  }

  #write(bytes: Buffer): boolean {
    const socket = this.#socket;
    if (!socket || socket.destroyed) return false;
    socket.write(bytes);
    return true;
  }

  #open(): void {
    const { broker, clientId } = this.#options;
    const keepalive = this.#options.keepaliveSeconds ?? DEFAULT_KEEPALIVE_S;
    this.#options.state?.("connecting");
    const socket = broker.tls
      ? connectTls({ host: broker.host, port: broker.port, servername: broker.host })
      : connectTcp({ host: broker.host, port: broker.port });
    this.#socket = socket;
    const reader = new PacketReader();
    const timeout = setTimeout(
      () => this.#fail(socket, "The broker did not answer in time."),
      this.#options.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS,
    );
    socket.once(broker.tls ? "secureConnect" : "connect", () => {
      socket.write(connectPacket(clientId, keepalive));
    });
    socket.on("data", (chunk: Buffer) => {
      let packets: Packet[];
      try {
        packets = reader.push(chunk);
      } catch (error) {
        this.#fail(socket, error instanceof Error ? error.message : String(error));
        return;
      }
      this.#lastHeard = Date.now();
      for (const found of packets) {
        if (found.type === PacketType.connack) {
          clearTimeout(timeout);
          const code = found.body[1];
          if (code !== 0) {
            this.#fail(socket, `The broker refused the connection (code ${code}).`);
            return;
          }
          this.#onConnected(socket, keepalive);
        } else if (found.type === PacketType.publish) {
          const { topic, payload } = readPublish(found);
          try {
            this.#options.message(topic, payload);
          } catch (error) {
            console.error("Handling an MQTT message failed:", error);
          }
        }
      }
    });
    socket.on("error", (error) => this.#fail(socket, error.message));
    socket.on("close", () => {
      clearTimeout(timeout);
      this.#fail(socket, "The broker closed the connection.");
    });
  }

  #onConnected(socket: Socket, keepalive: number): void {
    this.#connected = true;
    this.#delay = this.#options.retryMs?.min ?? 1_000;
    for (const topic of this.#topics) socket.write(subscribePacket(this.#nextId(), topic));
    this.#options.state?.("connected");
    // A ping every half keepalive; a link that stayed silent for 1.5 keepalives is dead even if TCP says not.
    this.#ping = setInterval(
      () => {
        if (Date.now() - this.#lastHeard > keepalive * 1500) {
          this.#fail(socket, "The broker stopped answering.");
          return;
        }
        socket.write(packet(0xc0));
      },
      (keepalive * 1000) / 2,
    );
  }

  /** Drops the socket and plans the next attempt, once per socket. */
  #fail(socket: Socket, reason: string): void {
    if (this.#socket !== socket) return;
    const wasConnected = this.#connected;
    this.#drop();
    socket.destroy();
    if (this.#closed) return;
    this.#options.state?.("connecting", reason);
    const delay = wasConnected ? (this.#options.retryMs?.min ?? 1_000) : this.#delay;
    this.#delay = Math.min(delay * 2, this.#options.retryMs?.max ?? 60_000);
    this.#retry = setTimeout(() => {
      this.#retry = undefined;
      if (!this.#closed) this.#open();
    }, delay);
  }

  #drop(): void {
    clearInterval(this.#ping);
    this.#ping = undefined;
    this.#connected = false;
    this.#socket = undefined;
  }
}
