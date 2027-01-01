export async function readBoundedResponseBody(
  res: Response,
  effectiveLimit: number,
  oversizeReason: (bytes: number) => string,
  signal?: AbortSignal,
): Promise<{ ok: true; buffer: Buffer } | { ok: false; reason: string }> {
  const declaredBytes = Number(res.headers.get("content-length"));
  if (declaredBytes > effectiveLimit) {
    await res.body?.cancel().catch(() => {});
    return { ok: false, reason: oversizeReason(declaredBytes) };
  }
  if (!res.body) {
    if (signal?.aborted) {
      return { ok: false, reason: "timeout" };
    }
    const raw = await res.arrayBuffer();
    if (raw.byteLength > effectiveLimit) {
      return { ok: false, reason: oversizeReason(raw.byteLength) };
    }
    return { ok: true, buffer: Buffer.from(raw) };
  }

  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let received = 0;
  try {
    while (true) {
      if (signal?.aborted) {
        await reader.cancel().catch(() => {});
        return { ok: false, reason: "timeout" };
      }
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      received += value.byteLength;
      if (received > effectiveLimit) {
        await reader.cancel().catch(() => {});
        return { ok: false, reason: oversizeReason(received) };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  return { ok: true, buffer: Buffer.concat(chunks, received) };
}

export async function readResponseTextWithCap(res: Response, maxBytes: number): Promise<string> {
  const result = await readBoundedResponseBody(res, maxBytes,
    bytes => `Response body exceeds limit (${bytes} > ${maxBytes} bytes)`);
  if (!result.ok) throw new Error(result.reason);
  return result.buffer.toString("utf8");
}
