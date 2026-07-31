// Dials /v1/ws and prints every message it receives, one per line, for
// scripts/smoke.sh.
import WebSocket from "ws";

const ws = new WebSocket(process.env.WS_URL, {
  headers: { Authorization: "Bearer " + process.env.TOKEN },
});

ws.on("open", () => console.log("connected"));
ws.on("message", (data) => console.log(data.toString()));
ws.on("error", (err) => {
  console.error("wsprobe: dial failed:", err.message);
  process.exit(1);
});
setTimeout(() => process.exit(0), 60_000);
