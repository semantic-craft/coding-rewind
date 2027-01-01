export const MAX_COMPLETION_BYTES = 512 * 1024;
const QWEN_NON_THINKING_PREFIXES = ["qwen3", "qwen-flash", "qwen-plus", "qwen-turbo"];

export function isDashscopeHost(baseUrl: string): boolean {
  try {
    const host = new URL(baseUrl).hostname.toLowerCase();
    return host === "aliyuncs.com" || host.endsWith(".aliyuncs.com") || host.includes("dashscope");
  } catch {
    return false;
  }
}

export function supportsDisableThinking(model: string): boolean {
  const lower = model.trim().toLowerCase();
  const base = lower.split("/").pop() ?? lower;
  if (lower.includes("r1") || lower.includes("reasoner") || base.includes("thinking") || base.startsWith("qwq")) {
    return false;
  }
  return QWEN_NON_THINKING_PREFIXES.some((p) => base === p || base.startsWith(`${p}-`) || base.startsWith(`${p}.`));
}

export function extractCompletionText(respJson: unknown): string | null {
  if (!respJson || typeof respJson !== "object") return null;
  const choices = (respJson as { choices?: unknown }).choices;
  if (!Array.isArray(choices) || choices.length === 0) return null;
  const message = (choices[0] as { message?: unknown } | undefined)?.message;
  if (!message || typeof message !== "object") return null;
  const content = (message as { content?: unknown }).content;
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    const parts = content
      .map((part) => {
        if (typeof part === "string") return part;
        if (part && typeof part === "object" && "text" in part && typeof part.text === "string") {
          return part.text;
        }
        return "";
      })
      .filter(Boolean);
    return parts.length > 0 ? parts.join("") : null;
  }
  return null;
}

function tryParseJsonRecord(text: string): Record<string, unknown> | null {
  try {
    const parsed = JSON.parse(text);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
  } catch {
    // ignore invalid JSON
  }
  return null;
}

export function parseCompletionObject(raw: string): Record<string, unknown> | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;

  const direct = tryParseJsonRecord(trimmed);
  if (direct) return direct;

  const fenced = trimmed.match(/```(?:json)?\s*(\{[\s\S]*\})\s*```/i);
  if (fenced) {
    const fromFence = tryParseJsonRecord(fenced[1]!);
    if (fromFence) return fromFence;
  }

  const start = trimmed.indexOf("{");
  const end = trimmed.lastIndexOf("}");
  if (start !== -1 && end > start) {
    return tryParseJsonRecord(trimmed.slice(start, end + 1));
  }
  return null;
}
