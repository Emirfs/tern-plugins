/** A failure worth telling as it is: one sentence for a person (an `/rpc` error, a command line's stderr). */
export class RequestError extends Error {}

/** A failure the calling agent should see and can act on; a tool call answers it as an error result. */
export class ToolError extends Error {}

export const errorText = (error: unknown): string => (error instanceof Error ? error.message : String(error));
