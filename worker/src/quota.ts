const gib = 1024 ** 3;

export interface Limits {
  maxFileBytes: number;
  dailyBytes: number;
  codeTTLms: number;
  permanentCode: boolean;
  customCode: boolean;
}

// The advertised limit is on the file the user picks, but what gets uploaded is
// the ciphertext: a 16-byte tag per 1 MiB chunk plus the sealed header. Without
// headroom a file exactly on the limit encrypts to just over it and is refused.
//
// The ceiling is not ours to raise: R2 rejects a single PUT above 4.995 GiB, so
// 5 GB has to mean 5e9 bytes (4.66 GiB) rather than 5 GiB, which is unuploadable.
const overhead = 1024 ** 2;
const freeFileBytes = 500_000_000 + overhead;
const paidFileBytes = 5_000_000_000 + overhead;

export function forBalance(cents: number): Limits {
  if (cents < 500) {
    return {
      maxFileBytes: freeFileBytes,
      dailyBytes: 10 * gib,
      codeTTLms: 10 * 60_000,
      permanentCode: false,
      customCode: false,
    };
  }
  return {
    maxFileBytes: paidFileBytes,
    dailyBytes: 50 * gib,
    codeTTLms: 60 * 60_000,
    permanentCode: true,
    customCode: true,
  };
}
