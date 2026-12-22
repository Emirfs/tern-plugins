/**
 * ESP boards on the internet, reached through public MQTT brokers with end-to-end AES-256-GCM envelopes:
 * device protocol v1 (ADR 0017), defined by the device firmware and not part of this repo.
 * The service's `DeviceManager` owns the registry and keys; this package only speaks the protocol.
 */

export {
  CameraError,
  type CameraResolution,
  type Snapshot,
  type SnapshotOptions,
  snapshot,
} from "./camera.ts";
export {
  DISPLAY_COLUMNS,
  DISPLAY_ROWS,
  displayLine,
  isAllowedCommand,
  isReadOnlyCommand,
  nameKey,
} from "./commands.ts";
export {
  type Body,
  EnvelopeError,
  KEY_BYTES,
  MAX_SKEW_S,
  open,
  parseKey,
  peekDevice,
  pythonJson,
  ReplayGuard,
  SeqClock,
  seal,
  topicDown,
  topicUp,
} from "./envelope.ts";
export {
  ARM_OPS,
  ARM_READ_OPS,
  type ArmOp,
  BOARD_KINDS,
  BOARDS,
  type BoardKind,
  type BoardProfile,
  boardOf,
  CAMERA_RESOLUTIONS,
  type CatalogCommand,
  COMMANDS,
  commandsFor,
  FAULTS,
  type FaultInfo,
  faultTitle,
  isBoardKind,
  LABEL_KEYS,
  LABEL_NONE,
  LABEL_OPS,
  type LabelOp,
  STM_WATCH_OPS,
  type StmWatchOp,
  WIFI_OPS,
  WIFI_READ_OPS,
  type WifiOp,
} from "./fieldai.ts";
export {
  checkStmAppImage,
  checkStmBootImage,
  crc32,
  crcHex,
  FirmwareError,
  type FirmwareManifest,
  parseBootInfo,
  parseManifest,
  publicPem,
  STM_BOOT_SIZE,
  sha256Hex,
  signedText,
  signingKey,
  signManifest,
  verifyManifest,
} from "./firmware.ts";
export {
  BROKERS,
  type BrokerStatus,
  type DeviceChannel,
  DeviceLink,
  type DeviceLinkOptions,
  type DeviceMessage,
  REQUEST_TIMEOUT_MS,
  type RequestOptions,
} from "./link.ts";
export { type Broker, MqttClient, type MqttState } from "./mqtt.ts";
export {
  type BootUpdateOptions,
  type BootUpdateResult,
  type EspUpdateResult,
  pushEspFirmware,
  pushStmApp,
  type StmImage,
  type StmUpdateResult,
  UPDATE_TIMING,
  UpdateError,
  type UpdateOptions,
  type UpdateProgress,
  type UpdateTiming,
  updateStmBootloader,
} from "./updates.ts";
