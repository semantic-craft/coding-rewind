import type { RequestHandler } from "express";

export function normalizePeerIp(raw: string | undefined): string {
  if (!raw) return "";
  let ip = raw.trim();
  const zoneIdx = ip.indexOf("%");
  if (zoneIdx >= 0) {
    ip = ip.slice(0, zoneIdx);
  }
  if (ip.toLowerCase().startsWith("::ffff:")) {
    ip = ip.slice("::ffff:".length);
  }
  return ip.toLowerCase();
}

export function peerGuardMiddleware(allowedPeerIps: readonly string[]): RequestHandler {
  const allowed = new Set(
    allowedPeerIps.map((ip) => normalizePeerIp(ip)).filter(Boolean),
  );

  if (allowed.size === 0) {
    return (_req, _res, next) => next();
  }

  return (req, res, next) => {
    const peerIp = normalizePeerIp(req.socket.remoteAddress);
    if (!peerIp || !allowed.has(peerIp)) {
      res.status(403).json({ error: "forbidden_peer" });
      return;
    }
    next();
  };
}
