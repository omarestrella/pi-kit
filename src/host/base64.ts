const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const lookup = new Uint8Array(128);

for (let index = 0; index < alphabet.length; index++) {
  lookup[alphabet.charCodeAt(index)] = index;
}

/** Standard base64 with padding. The native bridge moves bytes this way. */
export function encodeBase64(bytes: Uint8Array): string {
  let output = "";

  for (let index = 0; index < bytes.length; index += 3) {
    const a = bytes[index]!;
    const b = bytes[index + 1];
    const c = bytes[index + 2];
    output += alphabet[a >> 2];
    output += alphabet[((a & 3) << 4) | ((b ?? 0) >> 4)];
    output += b === undefined ? "=" : alphabet[((b & 15) << 2) | ((c ?? 0) >> 6)];
    output += c === undefined ? "=" : alphabet[c & 63];
  }

  return output;
}

export function decodeBase64(text: string): Uint8Array {
  const clean = text.replace(/[^A-Za-z0-9+/]/g, "");
  const bytes = new Uint8Array(Math.floor((clean.length * 3) / 4));
  let position = 0;

  for (let index = 0; index < clean.length; index += 4) {
    const a = lookup[clean.charCodeAt(index)]!;
    const b = lookup[clean.charCodeAt(index + 1)]!;
    const c = lookup[clean.charCodeAt(index + 2)]!;
    const d = lookup[clean.charCodeAt(index + 3)]!;
    bytes[position++] = (a << 2) | (b >> 4);

    if (index + 2 < clean.length) {
      bytes[position++] = ((b & 15) << 4) | (c >> 2);
    }

    if (index + 3 < clean.length) {
      bytes[position++] = ((c & 3) << 6) | d;
    }
  }

  return bytes.subarray(0, position);
}
