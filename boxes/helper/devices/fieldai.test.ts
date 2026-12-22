import { expect, test } from "bun:test";
import { isAllowedCommand, isReadOnlyCommand } from "./commands.ts";
import { BOARDS, boardOf, COMMANDS, commandsFor } from "./fieldai.ts";

test("a devices.json entry names its board, or its label implies one", () => {
  expect(boardOf({ board: "toshiba", label: "field-zero" })).toBe("toshiba");
  expect(boardOf({ label: "mhi-vrf-gateway" })).toBe("mhi");
  expect(boardOf({ label: "field-arm" })).toBe("arm");
  expect(boardOf({ board: "nope", label: "something" })).toBeUndefined();
});

test("profiles carry the firmware's targets and health flags", () => {
  expect(BOARDS.mhi).toMatchObject({
    appTarget: "stm-mhi",
    bootTarget: "stm-boot-mhi",
    safeFlag: "din_idle_high",
  });
  expect(BOARDS.lg).toMatchObject({ appTarget: "stm-lg", stmDevice: "lg-wired-stm32" });
  expect(BOARDS.lg.bootTarget).toBeUndefined();
  expect(BOARDS.arm).toMatchObject({ espTarget: "esp-arm" });
  expect(BOARDS.arm.appTarget).toBeUndefined();
});

test("every catalog command passes the firmware's allow-list, and its read flag agrees", () => {
  for (const command of COMMANDS) {
    const sample = command.syntax
      .replace("<pin> <in|up|down|out|od> [0|1]", "5 out 1")
      .replace(/<A-F>/, "A")
      .replace(/<0\|1>/, "1")
      .replace(/<pin>/, "5")
      .replace(/<offset> <n>/, "0 128")
      .replace(/<[^>]+>/g, "1")
      .replace(/\[[^\]]+\]/g, "")
      .replace(/ …/g, "")
      .replace(/<ON\|OFF\|SET\|CLEAR>/, "OFF")
      .trim();
    expect(isAllowedCommand(sample)).toBe(true);
    if (!sample.includes("|")) expect([sample, isReadOnlyCommand(sample)]).toEqual([sample, command.reads]);
  }
});

test("status reads of the bus and radio no longer count as changes", () => {
  for (const read of [
    "STM BUS STATUS",
    "STM BUS STATS",
    "STM BUS READ 12",
    "STM RF RAW READ 0",
    "STM BLU R 0 128",
  ])
    expect(isReadOnlyCommand(read)).toBe(true);
  for (const change of [
    "STM BUS PULL",
    "STM BUS SEND 0102",
    "STM RF READ",
    "STM BUS ARM 60",
    "STM BLU W 0 00",
  ])
    expect(isReadOnlyCommand(change)).toBe(false);
});

test("the arm box has no STM commands; an STM board has no arm-only ones", () => {
  expect(commandsFor("arm").some((command) => command.syntax.startsWith("STM"))).toBe(false);
  expect(commandsFor("arm").some((command) => command.syntax === "STATUS")).toBe(true);
  expect(commandsFor("lg").some((command) => command.syntax.startsWith("STM BUS MASTER"))).toBe(false);
  expect(commandsFor("mhi").some((command) => command.syntax.startsWith("STM BUS MASTER"))).toBe(true);
});
