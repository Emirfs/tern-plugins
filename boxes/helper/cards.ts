/**
 * Protocol cards: one per protocol worked out on a box (an air conditioner's RF frames, a bus). A card lives in
 * its box's home and nowhere else: `protocols/<title>-<id>.json` is the card, the `.md` report and the `.xlsx`
 * sheet beside it say the same for people, and `protocols.xlsx` / `protocols.json` list them all.
 */
import { mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { RequestError } from "./errors.ts";
import { type DeviceHomes, slugOf } from "./homes.ts";
import {
  checked,
  type FindingEvidence,
  type ProtocolCard,
  type ProtocolCardInput,
  type ProtocolCommand,
  type ProtocolField,
  protocolCardRule,
} from "./types.ts";
import { type Cell, type Sheet, writeXlsx } from "./xlsx.ts";

/** The format name a card's JSON carries, so software can tell what it reads. */
export const PROTOCOL_JSON_FORMAT = "boxes.protocol/1";
/** Cards written before this plugin carry the earlier name; they are the same card. */
const READABLE_FORMATS: ReadonlySet<unknown> = new Set([PROTOCOL_JSON_FORMAT, "vidar.protocol/1"]);
/** A card file larger than this is not one. */
const CARD_BYTES = 4 * 1024 * 1024;
const INDEX_FILE = "protocols.json";

/** Hex frames (`AA 55 2C`, `aa552c`, `0xAA,0x55`) split into bytes; undefined when the text is not one. */
export function bytesOf(frame: string): string[] | undefined {
  const text = frame.trim().replace(/0x/gi, "");
  if (!/^[0-9a-f\s,:-]+$/i.test(text)) return undefined;
  const parts = text.split(/[\s,:-]+/).filter(Boolean);
  const bytes =
    parts.length === 1 && parts[0] && parts[0].length % 2 === 0
      ? (parts[0].match(/../g) ?? [])
      : parts.every((part) => part.length <= 2)
        ? parts.map((part) => part.padStart(2, "0"))
        : undefined;
  return bytes && bytes.length > 0 ? bytes.map((b) => b.toUpperCase()) : undefined;
}

export class ProtocolCards {
  readonly #homes: DeviceHomes;
  readonly #now: () => number;

  constructor(deps: { homes: DeviceHomes; now?: () => number }) {
    this.#homes = deps.homes;
    this.#now = deps.now ?? Date.now;
  }

  /** The box's cards, read from its home, newest first. A file that is not a card is left out. */
  list(deviceId: string): ProtocolCard[] {
    const home = this.#homes.pathOf(deviceId);
    if (!home) return [];
    const folder = join(home, "protocols");
    let names: string[];
    try {
      names = readdirSync(folder);
    } catch {
      return [];
    }
    const byId = new Map<string, ProtocolCard>();
    for (const name of names) {
      if (!name.toLowerCase().endsWith(".json") || name === INDEX_FILE) continue;
      try {
        const file = join(folder, name);
        if (statSync(file).size > CARD_BYTES) continue;
        const raw = JSON.parse(readFileSync(file, "utf8").replace(/^\uFEFF/, "")) as { format?: unknown };
        if (!READABLE_FORMATS.has(raw?.format)) continue;
        const card = { ...checked<Omit<ProtocolCard, "deviceId">>(protocolCardRule, raw, "card"), deviceId };
        const known = byId.get(card.id);
        if (!known || card.updatedAt > known.updatedAt) byId.set(card.id, card);
      } catch {
        // Not a card of this plugin's.
      }
    }
    return [...byId.values()].sort(
      (a, b) => b.updatedAt.localeCompare(a.updatedAt) || a.title.localeCompare(b.title),
    );
  }

  /**
   * A card as a person reads it: its Markdown report (the file in the home when it is there, else written
   * from the card) and where its report, sheet and JSON are.
   */
  report(
    device: { id: string; label: string },
    cardId: string,
  ): { card: ProtocolCard; markdown: string; file?: string; sheet?: string; json?: string } {
    const card = this.list(device.id).find((each) => each.id === cardId);
    if (!card) throw new RequestError(`No protocol card ${cardId} on this device.`);
    const folder = join(this.#homes.need(device.id), "protocols");
    const stem = join(folder, `${slugOf(card.title) || "protocol"}-${card.id}`);
    const there = (file: string) => (statSync(file, { throwIfNoEntry: false })?.isFile() ? file : undefined);
    const file = there(`${stem}.md`);
    const sheet = there(`${stem}.xlsx`);
    const json = there(`${stem}.json`);
    let markdown: string | undefined;
    if (file && statSync(file).size <= CARD_BYTES) markdown = readFileSync(file, "utf8").replace(/^\uFEFF/, "");
    return {
      card,
      markdown: markdown ?? cardReport(card, device.label),
      ...(file ? { file } : {}),
      ...(sheet ? { sheet } : {}),
      ...(json ? { json } : {}),
    };
  }

  /** Adds a card, or updates the one with `id`; returns it as stored. */
  save(device: { id: string; label: string }, input: ProtocolCardInput): ProtocolCard {
    const folder = join(this.#homes.need(device.id), "protocols");
    const cards = this.list(device.id);
    const existing = input.id ? cards.find((card) => card.id === input.id) : undefined;
    if (input.id && !existing) throw new RequestError(`No protocol card ${input.id} on this device.`);
    // A save that leaves the tables out keeps the ones the card has.
    const commands = input.commands ?? existing?.commands ?? [];
    const fields = input.fields ?? existing?.fields ?? [];
    checkFindings(commands, fields, input.confidence);
    const card: ProtocolCard = {
      ...checked<Omit<ProtocolCard, "deviceId">>(
        protocolCardRule,
        {
          ...input,
          id: existing?.id ?? crypto.randomUUID().slice(0, 8),
          examples: input.examples.slice(0, 50),
          commands: commands.length > 0 ? commands : undefined,
          fields: fields.length > 0 ? fields : undefined,
          updatedAt: new Date(this.#now()).toISOString(),
        },
        "card",
      ),
      deviceId: device.id,
    };
    mkdirSync(folder, { recursive: true });
    const stem = `${slugOf(card.title) || "protocol"}-${card.id}`;
    writeFileSync(join(folder, `${stem}.md`), cardReport(card, device.label));
    writeFileSync(join(folder, `${stem}.xlsx`), writeXlsx(cardSheets(card)));
    writeFileSync(join(folder, `${stem}.json`), jsonText(cardJson(card, device.label)));
    // A retitled card leaves its old files behind: they end with its id.
    for (const name of readdirSync(folder)) {
      const id = /-([^-]+)\.(md|xlsx|json)$/.exec(name)?.[1];
      if (id === card.id && !name.startsWith(`${stem}.`)) rmSync(join(folder, name), { force: true });
    }
    const all = [card, ...cards.filter((other) => other.id !== card.id)];
    writeFileSync(join(folder, "protocols.xlsx"), writeXlsx([indexSheet(all)]));
    writeFileSync(
      join(folder, INDEX_FILE),
      jsonText({ format: PROTOCOL_JSON_FORMAT, protocols: all.map((each) => cardJson(each, device.label)) }),
    );
    return card;
  }

  /**
   * Writes one command or one field into a card at once: one with the same name (a field: the same name and
   * byte) is replaced, else it is added. A card that was confirmed falls back to partial when a guess joins it.
   */
  saveFinding(
    device: { id: string; label: string },
    cardId: string,
    finding: { command: ProtocolCommand } | { field: ProtocolField },
  ): ProtocolCard {
    const card = this.list(device.id).find((c) => c.id === cardId);
    if (!card)
      throw new RequestError(`No protocol card ${cardId} on this device; protocol_card list shows them.`);
    const key = (text: string) => text.trim().toLowerCase();
    let commands = card.commands ?? [];
    let fields = card.fields ?? [];
    let guess: boolean;
    if ("command" in finding) {
      const next = finding.command;
      const at = commands.findIndex((c) => key(c.name) === key(next.name));
      commands = at < 0 ? [...commands, next] : commands.map((c, i) => (i === at ? next : c));
      guess = next.status !== "verified";
    } else {
      const next = finding.field;
      const at = fields.findIndex((f) => key(f.name) === key(next.name) && key(f.byte) === key(next.byte));
      fields = at < 0 ? [...fields, next] : fields.map((f, i) => (i === at ? next : f));
      guess = next.status !== "verified";
    }
    const { deviceId: _device, updatedAt: _at, ...input } = card;
    return this.save(device, {
      ...input,
      commands,
      fields,
      confidence: guess && card.confidence === "confirmed" ? "partial" : card.confidence,
    });
  }
}

/**
 * The rules of a card's tables: a verified finding names its evidence, and a card is confirmed only when it
 * has commands and every one of them is verified.
 */
function checkFindings(
  commands: readonly ProtocolCommand[],
  fields: readonly ProtocolField[],
  confidence: ProtocolCard["confidence"],
): void {
  const unproven = [
    ...commands
      .filter((c) => c.status === "verified" && !c.evidence?.length)
      .map((c) => `command "${c.name}"`),
    ...fields.filter((f) => f.status === "verified" && !f.evidence?.length).map((f) => `field "${f.name}"`),
  ];
  if (unproven.length > 0)
    throw new RequestError(
      `Verified needs evidence (the unit's answer on the bus, a camera photo, the owner's word): ${unproven.join(", ")}. Give its evidence, or keep it a guess.`,
    );
  if (confidence !== "confirmed") return;
  if (commands.length === 0)
    throw new RequestError(
      "A card is confirmed only with its commands, each verified. Add them, or say partial.",
    );
  const guesses = commands.filter((c) => c.status !== "verified").map((c) => c.name);
  if (guesses.length > 0)
    throw new RequestError(
      `A card is confirmed only when every command is verified; still guesses: ${guesses.join(", ")}. Say partial until then.`,
    );
}

/** What one finding's evidence reads as in a cell or a table: "bus: A5 01 …; owner: it turned on". */
function evidenceText(evidence: readonly FindingEvidence[] | undefined): string {
  return (evidence ?? []).map((e) => `${e.kind}: ${e.detail}`).join("; ");
}

const DIRECTION: Record<NonNullable<ProtocolCommand["direction"]>, string> = {
  to_unit: "board → unit",
  from_unit: "unit → board",
  both: "both",
};

/** A Markdown table cell: one line, its pipes escaped. */
const mdCell = (text: string | undefined) => (text ?? "").replaceAll("|", "\\|").replaceAll("\n", " ");

function cardReport(card: ProtocolCard, label: string): string {
  const facts: [string, string | undefined][] = [
    ["Medium", card.medium],
    ["Brand", card.brand],
    ["Model", card.model],
    ["Frequency", card.frequency],
    ["Encoding", card.encoding],
    ["Checksum", card.checksum],
    ["Confidence", card.confidence],
    ["Updated", card.updatedAt],
  ];
  const commands = card.commands ?? [];
  const fields = card.fields ?? [];
  const commandTable =
    commands.length > 0
      ? `\n## Commands\n\n| Command | What it does | Direction | Frame | Parameters | Status | Evidence |\n| --- | --- | --- | --- | --- | --- | --- |\n${commands
          .map(
            (c) =>
              `| ${mdCell(c.name)} | ${mdCell(c.meaning)} | ${c.direction ? DIRECTION[c.direction] : ""} | ${c.frame ? `\`${mdCell(c.frame)}\`` : ""} | ${mdCell(c.params)} | ${c.status} | ${mdCell(evidenceText(c.evidence))} |`,
          )
          .join("\n")}\n`
      : "";
  const fieldTable =
    fields.length > 0
      ? `\n## Fields\n\n| Byte | Bits | Field | Values and meaning | Unit | Status | Evidence |\n| --- | --- | --- | --- | --- | --- | --- |\n${fields
          .map(
            (f) =>
              `| ${mdCell(f.byte)} | ${mdCell(f.bits)} | ${mdCell(f.name)} | ${mdCell(f.values)} | ${mdCell(f.unit)} | ${f.status} | ${mdCell(evidenceText(f.evidence))} |`,
          )
          .join("\n")}\n`
      : "";
  return `# ${card.title}

Protocol card \`${card.id}\` of ${label}, written from the card by the Boxes plugin. The Excel sheet beside it has
the same content, with each example frame split into bytes; the JSON file is the card itself.

| | |
| --- | --- |
${facts
  .filter((row): row is [string, string] => Boolean(row[1]))
  .map(([name, value]) => `| ${name} | ${mdCell(value)} |`)
  .join("\n")}
${commandTable}${fieldTable}${card.layout ? `\n## Frame layout\n\n${card.layout}\n` : ""}${
  card.examples.length > 0
    ? `\n## Examples\n\n${card.examples.map((example, i) => `${i + 1}. \`${example}\``).join("\n")}\n`
    : ""
}${card.notes ? `\n## Notes\n\n${card.notes}\n` : ""}`;
}

function cardSheets(card: ProtocolCard): Sheet[] {
  const facts: [string, Cell][] = [
    ["Title", card.title],
    ["Id", card.id],
    ["Medium", card.medium],
    ["Brand", card.brand],
    ["Model", card.model],
    ["Frequency", card.frequency],
    ["Encoding", card.encoding],
    ["Frame layout", card.layout],
    ["Checksum", card.checksum],
    ["Confidence", card.confidence],
    ["Notes", card.notes],
    ["Updated", card.updatedAt],
  ];
  const commands: Sheet = {
    name: "Commands",
    rows: [
      ["Command", "What it does", "Direction", "Frame", "Parameters", "Status", "Evidence"],
      ...(card.commands ?? []).map((c) => [
        c.name,
        c.meaning,
        c.direction ? DIRECTION[c.direction] : null,
        c.frame,
        c.params,
        c.status,
        evidenceText(c.evidence),
      ]),
    ],
    widths: [24, 50, 14, 40, 30, 10, 50],
  };
  const fields: Sheet = {
    name: "Fields",
    rows: [
      ["Byte", "Bits", "Field", "Values and meaning", "Unit", "Status", "Evidence"],
      ...(card.fields ?? []).map((f) => [
        f.byte,
        f.bits,
        f.name,
        f.values,
        f.unit,
        f.status,
        evidenceText(f.evidence),
      ]),
    ],
    widths: [8, 8, 24, 50, 8, 10, 50],
  };
  const split = card.examples.map((example) => bytesOf(example));
  const width = Math.max(0, ...split.map((bytes) => bytes?.length ?? 0));
  const examples: Sheet = {
    name: "Examples",
    rows: [
      ["#", "Frame", "Bytes", ...Array.from({ length: width }, (_, i) => `B${i}`)],
      ...card.examples.map((example, i) => {
        const bytes = split[i];
        return [i + 1, example, bytes?.length ?? null, ...(bytes ?? [])];
      }),
    ],
    widths: [5, 50, 7, ...Array.from({ length: width }, () => 5)],
  };
  return [
    { name: "Card", rows: [["Field", "Value"], ...facts], widths: [16, 80] },
    commands,
    fields,
    examples,
  ];
}

/** Pretty JSON with a closing newline. */
const jsonText = (value: unknown) => `${JSON.stringify(value, null, 2)}\n`;

/** A card as its JSON file keeps it: every table, empty ones as empty lists. */
function cardJson(card: ProtocolCard, label: string) {
  const { deviceId, ...rest } = card;
  return {
    format: PROTOCOL_JSON_FORMAT,
    device: { id: deviceId, label },
    ...rest,
    commands: card.commands ?? [],
    fields: card.fields ?? [],
  };
}

function indexSheet(cards: ProtocolCard[]): Sheet {
  return {
    name: "Protocols",
    rows: [
      [
        "Title",
        "Medium",
        "Brand",
        "Model",
        "Frequency",
        "Encoding",
        "Checksum",
        "Confidence",
        "Commands",
        "Verified",
        "Fields",
        "Examples",
        "Updated",
        "Id",
      ],
      ...cards.map((card) => [
        card.title,
        card.medium,
        card.brand,
        card.model,
        card.frequency,
        card.encoding,
        card.checksum,
        card.confidence,
        card.commands?.length ?? 0,
        card.commands?.filter((c) => c.status === "verified").length ?? 0,
        card.fields?.length ?? 0,
        card.examples.length,
        card.updatedAt,
        card.id,
      ]),
    ],
  };
}
