/**
 * `doctor`: what the helper needs to work, checked one by one without the daemon: bun's version, the data
 * directory, `config.json`, the credential store, the port, the brokers and each box's key.
 */
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { buildHash } from "./build.ts";
import { type Probe, samePath } from "./client.ts";
import { BROKERS, type Broker, MqttClient, parseKey } from "./devices/index.ts";
import { errorText } from "./errors.ts";
import { keySecret } from "./manager.ts";
import { readConfig } from "./paths.ts";
import type { SecretStore } from "./secrets.ts";

/** `Bun.secrets` came with this version. */
const BUN_MINIMUM = "1.2.21";
const BROKER_MS = 8_000;

export interface Check {
  ok: boolean;
  line: string;
}

export interface DoctorDeps {
  dataDir: string;
  /** The port the daemon of this data directory listens on. */
  port: number;
  secrets: SecretStore;
  probe(port: number): Promise<Probe>;
  brokers?: readonly Broker[];
  bunVersion?: string;
  brokerMs?: number;
}

/** Whether version `a` is at least `b`, part by part. */
function atLeast(a: string, b: string): boolean {
  const [left, right] = [a, b].map((version) => version.split(/[.-]/).map((part) => Number.parseInt(part, 10) || 0));
  for (let i = 0; i < 3; i++) {
    const difference = (left?.[i] ?? 0) - (right?.[i] ?? 0);
    if (difference !== 0) return difference > 0;
  }
  return true;
}

/** Whether a broker takes an MQTT connection in time. */
function reaches(broker: Broker, timeoutMs: number): Promise<string | undefined> {
  const { promise, resolve } = Promise.withResolvers<string | undefined>();
  let last = "no answer";
  const client = new MqttClient({
    broker,
    clientId: `fai-boxes-doctor-${process.pid}`,
    message: () => {},
    state: (state, error) => {
      if (state === "connected") resolve(undefined);
      else if (error) last = error;
    },
  });
  const timer = setTimeout(() => resolve(last), timeoutMs);
  client.start();
  return promise.finally(() => {
    clearTimeout(timer);
    client.close();
  });
}

export async function doctor(deps: DoctorDeps): Promise<Check[]> {
  const checks: Check[] = [];
  const add = (ok: boolean, line: string) => checks.push({ ok, line });

  const bun = deps.bunVersion ?? Bun.version;
  add(
    atLeast(bun, BUN_MINIMUM),
    atLeast(bun, BUN_MINIMUM) ? `bun ${bun}` : `bun ${bun} is older than ${BUN_MINIMUM}; update bun.`,
  );

  try {
    mkdirSync(deps.dataDir, { recursive: true });
    const file = join(deps.dataDir, `.doctor-${process.pid}`);
    writeFileSync(file, "");
    rmSync(file);
    add(true, `data directory ${deps.dataDir}`);
  } catch (error) {
    add(false, `data directory ${deps.dataDir} cannot be written: ${errorText(error)}`);
  }

  for (const problem of readConfig(deps.dataDir).problems) add(false, problem);

  let store = true;
  try {
    await deps.secrets.set("doctor:probe", "ok");
    store = (await deps.secrets.get("doctor:probe")) === "ok";
    await deps.secrets.delete("doctor:probe");
    add(store, store ? "credential store" : "credential store does not give back what was put in.");
  } catch (error) {
    store = false;
    add(false, `credential store does not work: ${errorText(error)}`);
  }

  const { port } = deps;
  const found = await deps.probe(port);
  if (found.state === "none") add(true, `port ${port} is free (boxd is not running)`);
  else if (found.state === "foreign") add(false, `port ${port} is used by another program.`);
  else if (!samePath(found.health.data, deps.dataDir))
    add(false, `port ${port} is used by a boxd for ${found.health.data}.`);
  else {
    const stale = found.health.build === buildHash() ? "" : ", an older build: the next ensure replaces it";
    add(true, `port ${port}: boxd runs (pid ${found.health.pid}${stale})`);
    for (const problem of found.health.problems) add(false, `boxd reports: ${problem}`);
  }

  // A board sits on whichever broker it reached last, so one that is down is a failure even when the other answers.
  const brokers = deps.brokers ?? BROKERS;
  const reached = await Promise.all(brokers.map((broker) => reaches(broker, deps.brokerMs ?? BROKER_MS)));
  brokers.forEach((broker, index) => {
    const failure = reached[index];
    const name = `broker ${broker.host}:${broker.port}`;
    add(failure === undefined, failure === undefined ? name : `${name} cannot be reached: ${failure}`);
  });

  let boxes: { id: string; label: string }[] = [];
  try {
    const stored = JSON.parse(readFileSync(join(deps.dataDir, "devices.json"), "utf8")) as { devices?: unknown };
    if (Array.isArray(stored.devices))
      boxes = stored.devices.filter(
        (box): box is { id: string; label: string } => typeof box?.id === "string" && typeof box.label === "string",
      );
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") add(false, `devices.json cannot be read: ${errorText(error)}`);
  }
  if (boxes.length === 0) add(true, "no boxes yet");
  for (const box of boxes) {
    const name = `key of ${box.label} (${box.id})`;
    if (!store) {
      add(false, `${name}: not checked, the credential store does not work.`);
      continue;
    }
    try {
      const hex = await deps.secrets.get(keySecret(box.id));
      if (hex === null) add(false, `${name} is not in the credential store; import the box again.`);
      else {
        parseKey(hex);
        add(true, name);
      }
    } catch {
      // Never the key itself, nor an error that could quote it.
      add(false, `${name} is not 64 hex characters; import the box again.`);
    }
  }
  return checks;
}
