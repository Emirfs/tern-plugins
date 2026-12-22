/**
 * What a board accepts in a `cmd` request, as the device firmware decides it (its command allow-list),
 * and which of those only read. The helper refuses anything else before it is sent, so
 * the agent learns at once instead of getting `not_allowed` back from the board.
 */

const EXACT: Record<string, true> = { STATUS: true, "STM STATUS": true, GPIO: true, "STM GPIO": true };
const PREFIXES = [
  "PING ",
  "STM PING ",
  "STM OLED ",
  "STM RF ",
  "STM BUS ",
  "GPIO ",
  "STM GPIO ",
  "STM BLU ",
] as const;

/** True for a command the firmware's `allowed()` accepts: one line, from its list. */
export function isAllowedCommand(cmd: string): boolean {
  if (cmd.includes("\n") || cmd.includes("\r")) return false;
  return EXACT[cmd] === true || PREFIXES.some((prefix) => cmd.startsWith(prefix));
}

/**
 * True only for commands that clearly change nothing on the board: status, ping, listing and reading pins,
 * the radio's and the bus's status, received frames by sequence number, the STM bootloader's info and bytes.
 * Everything else (GPIO mode/write, the OLED, the radio's mode/config/TX and its receive queue, sending on
 * or arming the bus, the bootloader) changes something and needs approval.
 */
export function isReadOnlyCommand(cmd: string): boolean {
  if (!isAllowedCommand(cmd)) return false;
  const words = cmd.split(" ");
  const [first, second, third] = words;
  if (cmd === "STATUS" || cmd === "STM STATUS" || first === "PING" || (first === "STM" && second === "PING"))
    return true;
  if (first === "GPIO")
    return words.length === 1 || second === "LIST" || (second === "READ" && words.length === 3);
  if (first === "STM" && second === "GPIO")
    return (
      words.length === 2 || third === "LIST" || ((third === "READ" || third === "PORT") && words.length === 4)
    );
  if (STM_READS.has(cmd)) return true;
  // Reads at a position: frames from a sequence number, raw capture edges, bootloader bytes.
  return /^STM (BUS READ \d+|RF RAW READ \d+|BLU R \d+ \d+)$/.test(cmd);
}

/** Whole STM commands that only report; `STM BUS PULL` and `STM RF READ` move a queue, so they are not here. */
const STM_READS = new Set([
  "STM RF STATUS",
  "STM RF RAW STATUS",
  "STM BLU INFO",
  "STM BUS STATUS",
  "STM BUS STATS",
  "STM BUS CFG",
  "STM BUS RXQ",
  "STM BUS PINS",
  "STM BUS MASTER STATUS",
]);

/** The OLED's text rows: 8 rows of 21 ASCII characters; rows 0-1 are the board's own status header. */
export const DISPLAY_ROWS = 8;
export const DISPLAY_COLUMNS = 21;

const FOLD: Record<string, string> = {
  ı: "i",
  İ: "I",
  ş: "s",
  Ş: "S",
  ğ: "g",
  Ğ: "G",
  ü: "u",
  Ü: "U",
  ö: "o",
  Ö: "O",
  ç: "c",
  Ç: "C",
};

/**
 * A line as the OLED can show it: Turkish letters folded to ASCII, accents dropped, anything else outside
 * printable ASCII removed, cut to 21 characters (the firmware cuts too, but the agent should see what shows).
 */
export function displayLine(text: string): string {
  const folded = [...text.replace(/[\r\n\t]+/g, " ")].map((char) => FOLD[char] ?? char).join("");
  return folded
    .normalize("NFKD")
    .replace(/[^\x20-\x7e]/g, "")
    .slice(0, DISPLAY_COLUMNS);
}

/** Folds case and Turkish letters, so "Işık", "ışık" and "IŞIK" name the same device. */
export function nameKey(text: string): string {
  return [...text.trim()]
    .map((char) => FOLD[char] ?? char)
    .join("")
    .toLowerCase();
}
