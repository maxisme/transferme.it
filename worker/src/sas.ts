import { codeWords } from "./codewords";
import { b64Decode, sha256, uuidBytes } from "./util";

// Caller order matters: pass (sender, recipient) consistently so both
// sides derive the same string.
export async function SAS(senderPubB64: string, recipientPubB64: string, transferID: string): Promise<string> {
  const sum = await sha256(b64Decode(senderPubB64)!, b64Decode(recipientPubB64)!, uuidBytes(transferID));
  const parts: string[] = [];
  for (let i = 0; i < 4; i++) {
    parts.push(codeWords[((sum[2 * i] << 8) | sum[2 * i + 1]) % codeWords.length]);
  }
  return parts.join("-");
}

// Rejection sampling over a uint16, matching randomCodeWordIndex in Go.
const rejectionCeiling = 50 * 1296;

export function randomCodeWords(n: number): string {
  const parts: string[] = [];
  while (parts.length < n) {
    const buf = new Uint8Array(2);
    crypto.getRandomValues(buf);
    const v = (buf[0] << 8) | buf[1];
    if (v >= rejectionCeiling) continue;
    parts.push(codeWords[v % codeWords.length]);
  }
  return parts.join("-");
}
