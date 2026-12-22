import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DeviceHomes } from "./homes.ts";
import {
  type PortInfo,
  parseWindowsPorts,
  SerialHub,
  type SerialLink,
  type SerialSystem,
  shellError,
  usbIds,
} from "./usb-serial.ts";

// Real time on purpose: the hub shows a line without its newline after 300 ms and lets ports go for 2 s.
const tick = (ms = 20) => Bun.sleep(ms);

/** A fake port: the test pushes bytes in and sees what was written and reset. */
class FakeLink implements SerialLink {
  written: string[] = [];
  resets = 0;
  closed = false;
  #data: ((bytes: Uint8Array) => void)[] = [];
  #close: ((reason?: string) => void)[] = [];
  constructor(
    readonly port: string,
    private readonly onReset?: () => void,
  ) {}
  write(bytes: Uint8Array) {
    this.written.push(new TextDecoder().decode(bytes));
  }
  reset() {
    this.resets++;
    this.onReset?.();
  }
  close() {
    this.closed = true;
    for (const listener of this.#close) listener();
  }
  onData(listener: (bytes: Uint8Array) => void) {
    this.#data.push(listener);
  }
  onClose(listener: (reason?: string) => void) {
    this.#close.push(listener);
  }
  print(text: string) {
    for (const listener of this.#data) listener(new TextEncoder().encode(text));
  }
  unplug(reason: string) {
    for (const listener of this.#close) listener(reason);
  }
}

let root: string;
let homes: DeviceHomes;
let ports: PortInfo[];
let listed: number;
let links: FakeLink[];
let ran: string[][];
let onReset: ((port: string) => void) | undefined;
let hub: SerialHub;
const devices = [
  { id: "fa-1", label: "Lab" },
  { id: "fa-2", label: "Test board" },
];

const system: SerialSystem = {
  list: async () => {
    listed += 1;
    return ports;
  },
  open: (port) => {
    const link = new FakeLink(port, () => onReset?.(port));
    links.push(link);
    return link;
  },
  esptool: async () => ["esptool"],
  run: async (command, line) => {
    ran.push(command);
    line("Writing at 0x00010000... (50 %)");
    line("Writing at 0x00020000... (100 %)");
    line("Hash of data verified.");
    return 0;
  },
};

const open = (id: string) => links.some((link) => !link.closed && link.port === hub.portOf(id));

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "boxes-usb-"));
  homes = new DeviceHomes({ root });
  for (const device of devices) homes.ensure({ ...device, aliases: [] });
  ports = [
    { port: "COM1", description: "Communications Port" },
    { port: "COM8", description: "USB Serial Device", vid: "303A", pid: "1001" },
    { port: "COM9", description: "USB Serial Device", vid: "303A", pid: "1001" },
  ];
  listed = 0;
  links = [];
  ran = [];
  onReset = undefined;
  hub = new SerialHub({
    system,
    homes: () => homes,
    devices: { list: () => devices, get: (id) => devices.find((d) => d.id === id) },
    changed: () => {},
    listEveryMs: 40,
    identifyWaitMs: 200,
    openSettleMs: 5,
  });
  hub.reload();
});

afterEach(() => {
  hub.stop();
  rmSync(root, { recursive: true, force: true });
});

test("Windows ports and USB ids are read from Plug and Play names", () => {
  expect(usbIds("USB\\VID_303A&PID_1001&MI_00\\7&2A0B")).toEqual({ vid: "303A", pid: "1001" });
  expect(usbIds("ACPI\\PNP0501\\1")).toEqual({});
  const json = JSON.stringify([
    { Name: "USB Serial Device (COM12)", PNPDeviceID: "USB\\VID_303A&PID_1001\\x" },
    { Name: "Communications Port (COM1)", PNPDeviceID: "ACPI\\PNP0501\\1" },
    { Name: "A printer", PNPDeviceID: "USB\\VID_1234&PID_5678\\y" },
  ]);
  expect(parseWindowsPorts(json)).toEqual([
    { port: "COM1", description: "Communications Port" },
    { port: "COM12", description: "USB Serial Device", vid: "303A", pid: "1001" },
  ]);
  // One port alone comes as an object, none as nothing.
  expect(parseWindowsPorts('{"Name":"CP210x (COM3)","PNPDeviceID":"USB\\\\VID_10C4&PID_EA60\\\\z"}')).toEqual([
    { port: "COM3", description: "CP210x", vid: "10C4", pid: "EA60" },
  ]);
  expect(parseWindowsPorts("")).toEqual([]);
});

test("PowerShell's CLIXML errors come out as their text", () => {
  expect(shellError('#< CLIXML\n<Objs><S S="Error">Access to the port \'COM8\' is denied._x000D__x000A_</S></Objs>')).toBe(
    "Access to the port 'COM8' is denied.",
  );
  expect(shellError("plain failure\n")).toBe("plain failure");
});

test("the ports are not listed until someone asks or a box is linked", async () => {
  await tick(120);
  expect(listed).toBe(0);
  expect((await hub.ports()).map((p) => [p.port, p.esp, p.open])).toEqual([
    ["COM1", false, false],
    ["COM8", true, false],
    ["COM9", true, false],
  ]);
  expect(listed).toBe(1);
  expect(await hub.esptool()).toEqual(["esptool"]);
  expect(links).toEqual([]);
  await tick(120);
  expect(listed).toBe(1);

  // With a link they are listed again and again, and no more once it is gone.
  hub.link("fa-1", "COM8");
  await tick(150);
  expect(listed).toBeGreaterThan(2);
  hub.link("fa-1", undefined);
  await tick(60);
  const after = listed;
  await tick(120);
  expect(listed).toBe(after);
});

test("a linked port is read into lines and the home's log; send and reset go to the board", async () => {
  await hub.ports();
  hub.link("fa-1", "COM8");
  expect(homes.usbPort("fa-1")).toBe("COM8");
  const link = links.at(-1) as FakeLink;
  expect(link.port).toBe("COM8");
  expect(hub.portOf("fa-1")).toBe("COM8");
  expect((await hub.ports()).find((p) => p.port === "COM8")).toMatchObject({ deviceId: "fa-1", open: true });
  link.print("\u001b[0;32mI (812) wifi: connected\u001b[0m\r\nE (900) rf: ti");
  link.print("meout\r\n");
  link.print("partial");
  await tick(400);
  const texts = hub.read("fa-1").map((l) => `${l.kind} ${l.text}`);
  expect(texts.slice(-3)).toEqual(["rx I (812) wifi: connected", "rx E (900) rf: timeout", "rx partial"]);
  expect(hub.read("fa-1", 10, "RF:").map((l) => l.text)).toEqual(["E (900) rf: timeout"]);
  hub.send("fa-1", "STATUS");
  expect(link.written).toEqual(["STATUS\n"]);
  hub.reset("fa-1");
  expect(link.resets).toBe(1);
  const day = readdirSync(join(root, "lab", "serial"))[0] as string;
  const log = readFileSync(join(root, "lab", "serial", day), "utf8");
  expect(log).toContain("< I (812) wifi: connected");
  expect(log).toContain("> STATUS");
  expect(log).toContain("# Reset through the serial port.");
});

test("a port has one box; unlinking closes it; an unplugged port reopens when it comes back", async () => {
  await hub.ports();
  hub.link("fa-1", "COM8");
  const first = links.at(-1) as FakeLink;
  hub.link("fa-2", "COM8");
  expect(first.closed).toBe(true);
  expect(homes.usbPort("fa-1")).toBeUndefined();
  expect(homes.usbPort("fa-2")).toBe("COM8");
  await hub.refresh();
  const second = links.at(-1) as FakeLink;
  second.unplug("the device was removed");
  expect(() => hub.send("fa-2", "x")).toThrow("not on this computer");
  ports = ports.filter((p) => p.port !== "COM8");
  await hub.refresh();
  expect(links).toHaveLength(2);
  ports.push({ port: "COM8", vid: "303A", pid: "1001" });
  await hub.refresh();
  expect(links).toHaveLength(3);
  expect(open("fa-2")).toBe(true);
  hub.link("fa-2", undefined);
  expect((links.at(-1) as FakeLink).closed).toBe(true);
  expect(() => hub.send("fa-2", "x")).toThrow("not linked");

  // A daemon that starts later reads the link from the home and opens the port by itself.
  hub.link("fa-1", "COM9");
  hub.stop();
  links = [];
  hub = new SerialHub({ system, homes: () => new DeviceHomes({ root }), devices: { list: () => devices, get: () => devices[0] }, changed: () => {} });
  hub.reload();
  await hub.refresh();
  expect(links.map((link) => link.port)).toEqual(["COM9"]);
});

test("identify resets each unlinked ESP board and links the box that comes online", async () => {
  // COM8 holds the board of fa-2, COM9 the one of fa-1; COM1 is no ESP and is left alone.
  onReset = (port) => {
    const id = port === "COM8" ? "fa-2" : "fa-1";
    const link = links.find((l) => l.port === port) as FakeLink;
    link.print("ESP-ROM:esp32s3-20210327\r\nrst:0x15 (USB_UART_CHIP_RESET)\r\n");
    setTimeout(() => hub.deviceEvent(id, { name: "online", at: new Date().toISOString(), data: {} }), 10);
  };
  const found = await hub.identify();
  expect(found).toEqual([
    { deviceId: "fa-2", port: "COM8" },
    { deviceId: "fa-1", port: "COM9" },
  ]);
  expect(links.map((l) => l.port)).toEqual(["COM8", "COM9"]);
  expect(links.every((l) => l.resets === 1 && l.closed)).toBe(true);
  // What a board printed while it booted is kept for the box found.
  expect(hub.read("fa-1").map((l) => l.text)).toContain("rst:0x15 (USB_UART_CHIP_RESET)");
  expect(homes.usbPort("fa-1")).toBe("COM9");
  await tick(2100);
  expect(open("fa-1")).toBe(true);
  await expect(hub.identify()).rejects.toThrow("No unlinked ESP board");
}, 10_000);

test("a board that never comes online is not linked", async () => {
  expect(await hub.identify()).toEqual([]);
  expect(homes.usbPort("fa-1")).toBeUndefined();
});

test("flashing closes the monitor, runs esptool, keeps a copy and reopens", async () => {
  await expect(hub.flash("fa-1", "x.bin", "0x10000")).rejects.toThrow("Link the device");
  await hub.ports();
  hub.link("fa-1", "COM8");
  const image = join(root, "app.bin");
  writeFileSync(image, "image");
  await expect(hub.flash("fa-1", join(root, "none.bin"), "0x10000")).rejects.toThrow("No image file");
  await expect(hub.flash("fa-1", image, "65536")).rejects.toThrow("offset is hex");
  const monitor = links.at(-1) as FakeLink;
  const output = await hub.flash("fa-1", image, "0x10000");
  expect(monitor.closed).toBe(true);
  expect(ran).toEqual([
    ["esptool", "--chip", "auto", "--port", "COM8", "--baud", "921600", "write_flash", "0x10000", image],
  ]);
  expect(output).toContain("Hash of data verified.");
  const notes = hub
    .read("fa-1")
    .filter((l) => l.kind === "note")
    .map((l) => l.text);
  expect(notes).toContain("Flashing: 50 %");
  expect(notes).toContain("Flashed app.bin at 0x10000.");
  expect(readdirSync(join(root, "lab", "firmware"))[0]).toEndWith("-0x10000-app.bin");
  expect(open("fa-1")).toBe(true);
  expect(existsSync(image)).toBe(true);
});

test("a failing port listing logs one short line until it works again", async () => {
  const failing = Object.assign(new Error("Command failed: powershell.exe -NoProfile -Command …\n    at stack"), {
    code: 66,
    stderr: "Get-CimInstance : Invalid class\r\nAt line:1 char:1",
  });
  const logged = spyOn(console, "error").mockImplementation(() => {});
  const back = spyOn(console, "log").mockImplementation(() => {});
  const listing = system.list;
  try {
    system.list = async () => {
      throw failing;
    };
    await hub.refresh();
    await hub.refresh();
    system.list = listing;
    await hub.refresh();
    expect(logged.mock.calls).toEqual([["Listing serial ports failed: exited 66: Get-CimInstance : Invalid class"]]);
    expect(back.mock.calls).toEqual([["Listing serial ports works again."]]);
  } finally {
    system.list = listing;
    logged.mockRestore();
    back.mockRestore();
  }
});
