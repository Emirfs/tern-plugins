/**
 * The daemon's own log file: one line per message with its time. It stays under its limit: when it grows past
 * it, the older half is dropped. Writing never throws: what is logged must not fail because the log could not
 * be written.
 */
import { appendFileSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { format } from "node:util";
import { writeAtomic } from "./paths.ts";

export const LOG_BYTES = 1024 * 1024;

export class LogFile {
  readonly #file: string;
  readonly #limit: number;
  #size = 0;

  constructor(file: string, limit: number = LOG_BYTES) {
    this.#file = file;
    this.#limit = limit;
    try {
      mkdirSync(dirname(file), { recursive: true });
      this.#size = statSync(file).size;
    } catch {
      // No log yet, or no place for one: `write` tries again.
    }
  }

  write(...message: unknown[]): void {
    try {
      const line = `${new Date().toISOString()} ${format(...message)}\n`;
      const bytes = Buffer.byteLength(line);
      if (this.#size + bytes > this.#limit) this.#trim();
      appendFileSync(this.#file, line);
      this.#size += bytes;
    } catch {
      // A log that cannot be written is a line lost, nothing more.
    }
  }

  /** Keeps the newer half, from the start of a line. */
  #trim(): void {
    const old = readFileSync(this.#file);
    const kept = old.subarray(Math.max(0, old.length - Math.floor(this.#limit / 2)));
    const whole = kept.subarray(kept.indexOf(0x0a) + 1);
    try {
      writeAtomic(this.#file, whole);
    } catch {
      // The file is held open by a reader (Windows refuses the rename): shortened where it is.
      writeFileSync(this.#file, whole);
    }
    this.#size = whole.length;
  }
}
