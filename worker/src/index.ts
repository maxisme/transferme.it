import type { Device, Env } from "./env";
import * as h from "./handlers";
import { sweep } from "./sweeper";
import { errResponse, isUUID } from "./util";

export { DeviceHub, Limiter } from "./do";

type Authed = (req: Request, env: Env, dev: Device, id: string) => Promise<Response>;

const transferActions: Record<string, Authed> = {
  complete: h.completeTransfer,
  cancel: h.cancelTransfer,
  accept: h.acceptTransfer,
  ack: h.ackTransfer,
  decline: h.declineTransfer,
};

async function handleWS(req: Request, env: Env, dev: Device): Promise<Response> {
  if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") {
    return new Response("expected websocket", { status: 426 });
  }
  const stub = env.DEVICE_HUB.get(env.DEVICE_HUB.idFromName(dev.id));
  return stub.fetch("https://hub/ws", { headers: req.headers });
}

function methodNotAllowed(): Response {
  return new Response("Method Not Allowed\n", { status: 405, headers: { "content-type": "text/plain; charset=utf-8" } });
}

function notFound(): Response {
  return new Response("404 page not found\n", { status: 404, headers: { "content-type": "text/plain; charset=utf-8" } });
}

async function route(req: Request, env: Env): Promise<Response> {
  const { pathname } = new URL(req.url);
  const method = req.method;

  if (pathname === "/healthz") {
    if (method !== "GET") return methodNotAllowed();
    return new Response("ok", { headers: { "content-type": "text/plain; charset=utf-8" } });
  }
  if (pathname === "/readyz") {
    if (method !== "GET") return methodNotAllowed();
    return h.readyz(env);
  }
  if (pathname === "/v1/devices") {
    if (method !== "POST") return methodNotAllowed();
    return h.createDevice(req, env);
  }

  const parts = pathname.split("/").filter(Boolean);
  const authedRoute =
    (pathname === "/v1/devices/token/rotate" && "POST") ||
    (pathname === "/v1/codes" && "POST") ||
    (pathname === "/v1/transfers/inbox" && "GET") ||
    (pathname === "/v1/transfers" && "POST") ||
    (pathname === "/v1/ws" && "GET") ||
    (parts.length === 4 && parts[0] === "v1" && parts[1] === "transfers" && parts[3] in transferActions && "POST");
  if (!authedRoute) return notFound();
  if (method !== authedRoute) return methodNotAllowed();

  const dev = await h.authenticate(req, env);
  if (dev instanceof Response) return dev;

  if (pathname === "/v1/devices/token/rotate") return h.rotateToken(req, env, dev);
  if (pathname === "/v1/codes") return h.createCode(req, env, dev);
  if (pathname === "/v1/transfers/inbox") return h.inbox(req, env, dev);
  if (pathname === "/v1/transfers") return h.createTransfer(req, env, dev);
  if (pathname === "/v1/ws") return handleWS(req, env, dev);

  if (!isUUID(parts[2])) return errResponse(404, "not_found", "transfer not found");
  return transferActions[parts[3]](req, env, dev, parts[2]);
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    try {
      return await route(req, env);
    } catch (e) {
      console.error("request failed", e);
      return errResponse(500, "internal", "internal error");
    }
  },

  async scheduled(_event: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(sweep(env));
  },
};
