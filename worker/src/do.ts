// DeviceHub replaces the Postgres LISTEN/NOTIFY hub: one instance per device
// id holds that device's websockets. Sockets are accepted through the
// hibernation API so idle connections cost nothing.
export class DeviceHub implements DurableObject {
  constructor(private state: DurableObjectState) {}

  async fetch(req: Request): Promise<Response> {
    const path = new URL(req.url).pathname;

    if (path === "/ws") {
      const pair = new WebSocketPair();
      this.state.acceptWebSocket(pair[1]);
      return new Response(null, { status: 101, webSocket: pair[0] });
    }

    if (path === "/publish") {
      const payload = await req.text();
      for (const ws of this.state.getWebSockets()) {
        try {
          ws.send(payload);
        } catch {
          // Best-effort delivery: clients reconcile via /v1/transfers/inbox.
        }
      }
      return new Response(null, { status: 204 });
    }

    return new Response("not found", { status: 404 });
  }

  webSocketMessage(): void {}
  webSocketClose(): void {}
  webSocketError(): void {}
}

// Workers have no shared in-process state, so the Go token-bucket limiter
// becomes a DO per key: cheaper than D1 (no writes) and, like the Go version,
// the bucket is in memory only and resets when the instance evicts.
export class Limiter implements DurableObject {
  private tokens = -1;
  private last = 0;

  async fetch(req: Request): Promise<Response> {
    const perMin = Number(new URL(req.url).searchParams.get("per_min"));
    const now = Date.now();
    if (this.tokens < 0) {
      this.tokens = perMin;
      this.last = now;
    }
    this.tokens = Math.min(perMin, this.tokens + ((now - this.last) * perMin) / 60_000);
    this.last = now;
    if (this.tokens < 1) return Response.json({ allow: false });
    this.tokens -= 1;
    return Response.json({ allow: true });
  }
}
