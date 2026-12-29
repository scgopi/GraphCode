import { closeSync, existsSync, openSync, readSync } from "node:fs";

const PIECE = 1024 * 1024;
const NEWLINE = 10;

/** Every line of a log, which can be hundreds of megabytes, without holding more than a piece of it. */
export function eachLine(path: string, visit: (bytes: Buffer, start: number, end: number) => void): void {
  if (!existsSync(path)) return;
  const file = openSync(path, "r");
  try {
    let buffer = Buffer.allocUnsafe(PIECE);
    let held = 0;
    for (;;) {
      if (held === buffer.length) buffer = Buffer.concat([buffer], buffer.length * 2);
      const read = readSync(file, buffer, held, buffer.length - held, null);
      if (read === 0) break;
      const filled = held + read;
      let start = 0;
      let end = buffer.indexOf(NEWLINE, held);
      while (end >= 0 && end < filled) {
        visit(buffer, start, end);
        start = end + 1;
        end = buffer.indexOf(NEWLINE, start);
      }
      buffer.copyWithin(0, start, filled);
      held = filled - start;
    }
    if (held > 0) visit(buffer, 0, held);
  } finally {
    closeSync(file);
  }
}

/** How `EventLog` begins every record. */
const head = /^\{"v":\d+,"seq":\d+,"at":"[^"\\]*","type":"(\w+)"/;
const HEAD_BYTES = 100;

/**
 * The records of these types. Others are passed over by their first bytes: nearly all of a log
 * is pieces of answers, and parsing them is what takes time.
 */
export function eachRecord<T extends { type: string }>(path: string, types: ReadonlySet<T["type"]>, visit: (record: T) => void): void {
  eachLine(path, (bytes, start, end) => {
    const type = head.exec(bytes.toString("latin1", start, Math.min(end, start + HEAD_BYTES)))?.[1];
    if (type !== undefined && !types.has(type)) return;
    const line = bytes.toString("utf8", start, end);
    if (!line.startsWith("{")) return;
    let record: T;
    try {
      record = JSON.parse(line) as T;
    } catch {
      return;
    }
    if (types.has(record.type)) visit(record);
  });
}
