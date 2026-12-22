import { expect, test } from "bun:test";
import { inflateRawSync } from "node:zlib";
import { columnName, writeXlsx } from "./xlsx.ts";

/**
 * Reads an archive the way a spreadsheet program does: from the end record to the central directory to each
 * file's own header, checking sizes and checksums on the way.
 */
function unzip(archive: Uint8Array): Record<string, string> {
  const bytes = Buffer.from(archive);
  const end = bytes.length - 22;
  expect(bytes.readUInt32LE(end)).toBe(0x06054b50);
  const count = bytes.readUInt16LE(end + 10);
  const files: Record<string, string> = {};
  let at = bytes.readUInt32LE(end + 16);
  expect(at + bytes.readUInt32LE(end + 12)).toBe(end);
  for (let i = 0; i < count; i++) {
    expect(bytes.readUInt32LE(at)).toBe(0x02014b50);
    const [crc, packed, size] = [bytes.readUInt32LE(at + 16), bytes.readUInt32LE(at + 20), bytes.readUInt32LE(at + 24)];
    const nameLength = bytes.readUInt16LE(at + 28);
    const name = bytes.subarray(at + 46, at + 46 + nameLength).toString("utf8");
    const local = bytes.readUInt32LE(at + 42);
    expect(bytes.readUInt32LE(local)).toBe(0x04034b50);
    expect(bytes.readUInt16LE(local + 8)).toBe(8);
    expect(bytes.readUInt32LE(local + 14)).toBe(crc);
    expect(bytes.subarray(local + 30, local + 30 + nameLength).toString("utf8")).toBe(name);
    const start = local + 30 + nameLength + bytes.readUInt16LE(local + 28);
    const data = inflateRawSync(bytes.subarray(start, start + packed));
    expect(data.length).toBe(size);
    expect(Bun.hash.crc32(data)).toBe(crc);
    files[name] = data.toString("utf8");
    at += 46 + nameLength + bytes.readUInt16LE(at + 30) + bytes.readUInt16LE(at + 32);
  }
  return files;
}

test("column names run A..Z, AA..", () => {
  expect([0, 25, 26, 27, 701, 702].map(columnName)).toEqual(["A", "Z", "AA", "AB", "ZZ", "AAA"]);
});

test("a workbook has its parts, sheets in order, and cells typed", () => {
  const files = unzip(
    writeXlsx([
      {
        name: "Frames",
        rows: [
          ["#", "Hex", "OK"],
          [1, "AA <55> & 2C", true],
          [2, null, false],
        ],
      },
      { name: "Frames", rows: [] },
      { name: "a/b:c*d?[e]", rows: [["Işık ölçümü"]] },
    ]),
  );
  expect(Object.keys(files)).toEqual([
    "[Content_Types].xml",
    "_rels/.rels",
    "xl/workbook.xml",
    "xl/_rels/workbook.xml.rels",
    "xl/styles.xml",
    "xl/worksheets/sheet1.xml",
    "xl/worksheets/sheet2.xml",
    "xl/worksheets/sheet3.xml",
  ]);
  const workbook = files["xl/workbook.xml"] as string;
  expect(workbook).toContain('name="Frames"');
  expect(workbook).toContain('name="Frames 2"');
  expect(workbook).toContain('name="a b c d  e"');
  const sheet = files["xl/worksheets/sheet1.xml"] as string;
  expect(sheet).toContain('<c r="A1" s="1" t="inlineStr"><is><t xml:space="preserve">#</t></is></c>');
  expect(sheet).toContain('<c r="A2" s="2"><v>1</v></c>');
  expect(sheet).toContain("AA &lt;55&gt; &amp; 2C");
  expect(sheet).toContain('<c r="C2" s="2" t="b"><v>1</v></c>');
  expect(sheet).not.toContain('r="B3"');
  expect(sheet).toContain('state="frozen"');
  expect(files["xl/worksheets/sheet3.xml"]).toContain("Işık ölçümü");
});

test("control characters are dropped and an empty workbook still opens", () => {
  expect(unzip(writeXlsx([{ name: "S", rows: [["a\u0001b"]] }]))["xl/worksheets/sheet1.xml"]).toContain(">ab<");
  expect(unzip(writeXlsx([]))["xl/worksheets/sheet1.xml"]).toBeDefined();
});
