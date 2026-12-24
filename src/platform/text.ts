import { decodeBase64, encodeBase64 } from "../host/base64";
import { DOMException } from "./abort";

export class TextEncoder {
  readonly encoding = "utf-8";

  encode(input = "") {
    const text = String(input);
    // No UTF-16 unit takes more than three bytes.
    const bytes = new Uint8Array(text.length * 3);

    return bytes.slice(0, this.encodeInto(text, bytes).written);
  }

  encodeInto(input: string, destination: Uint8Array) {
    let read = 0;
    let written = 0;

    while (read < input.length) {
      let point = input.codePointAt(read)!;
      const units = point > 0xffff ? 2 : 1;

      if (point >= 0xd800 && point <= 0xdfff) {
        point = 0xfffd;
      }

      const length = point < 0x80 ? 1 : point < 0x800 ? 2 : point < 0x10000 ? 3 : 4;

      if (written + length > destination.length) {
        break;
      }

      if (length === 1) {
        destination[written] = point;
      } else {
        for (let index = length - 1; index > 0; index--) {
          destination[written + index] = 0x80 | (point & 0x3f);
          point >>= 6;
        }

        destination[written] = ((0xf00 >> length) & 0xff) | point;
      }

      written += length;
      read += units;
    }

    return { read, written };
  }
}

const utf8Labels = ["utf-8", "utf8", "unicode-1-1-utf-8"];

export class TextDecoder {
  readonly encoding = "utf-8";
  readonly fatal: boolean;
  readonly ignoreBOM: boolean;
  #started = false;
  // The character being read: its bits so far, the bytes it still needs, and
  // the range its next byte must be in.
  #point = 0;
  #needed = 0;
  #lower = 0x80;
  #upper = 0xbf;

  constructor(label = "utf-8", options: { fatal?: boolean; ignoreBOM?: boolean } = {}) {
    if (!utf8Labels.includes(label.trim().toLowerCase())) {
      throw new RangeError(`The "${label}" encoding is not supported`);
    }

    this.fatal = options.fatal ?? false;
    this.ignoreBOM = options.ignoreBOM ?? false;
  }

  /** The Encoding Standard's UTF-8 decoder. */
  decode(input?: ArrayBuffer | ArrayBufferView, options: { stream?: boolean } = {}) {
    const bytes = !input
      ? new Uint8Array()
      : ArrayBuffer.isView(input)
        ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength)
        : new Uint8Array(input);

    let units: number[] = [];
    let text = "";

    const emit = (point: number) => {
      if (point > 0xffff) {
        units.push(0xd800 + ((point - 0x10000) >> 10), 0xdc00 + ((point - 0x10000) & 0x3ff));
      } else if (this.#started || point !== 0xfeff || this.ignoreBOM) {
        units.push(point);
      }

      this.#started = true;

      if (units.length > 4096) {
        text += String.fromCharCode(...units);
        units = [];
      }
    };

    const invalid = () => {
      this.#expect(0, 0);

      if (this.fatal) {
        this.#started = false;

        throw new TypeError("The encoded data was not valid utf-8");
      }

      emit(0xfffd);
    };

    for (let index = 0; index < bytes.length; index++) {
      const byte = bytes[index]!;

      if (this.#needed > 0) {
        if (byte < this.#lower || byte > this.#upper) {
          invalid();
          // This byte may start the next character.
          index--;
          continue;
        }

        this.#expect(this.#needed - 1, (this.#point << 6) | (byte & 0x3f));

        if (this.#needed === 0) {
          emit(this.#point);
        }
      } else if (byte < 0x80) {
        emit(byte);
      } else if (byte >= 0xc2 && byte <= 0xdf) {
        this.#expect(1, byte & 0x1f);
      } else if (byte >= 0xe0 && byte <= 0xef) {
        // The narrower ranges refuse overlong forms and surrogates.
        this.#expect(2, byte & 0xf, byte === 0xe0 ? 0xa0 : 0x80, byte === 0xed ? 0x9f : 0xbf);
      } else if (byte >= 0xf0 && byte <= 0xf4) {
        this.#expect(3, byte & 0x7, byte === 0xf0 ? 0x90 : 0x80, byte === 0xf4 ? 0x8f : 0xbf);
      } else {
        invalid();
      }
    }

    if (!options.stream) {
      if (this.#needed > 0) {
        invalid();
      }

      this.#started = false;
    }

    return text + String.fromCharCode(...units);
  }

  #expect(needed: number, point: number, lower = 0x80, upper = 0xbf) {
    this.#needed = needed;
    this.#point = point;
    this.#lower = lower;
    this.#upper = upper;
  }
}

export function atob(input: string) {
  const text = String(input).replace(/[\t\n\f\r ]/g, "");
  const unpadded = text.length % 4 === 0 ? text.replace(/={1,2}$/, "") : text;

  if (unpadded.length % 4 === 1 || /[^A-Za-z0-9+/]/.test(unpadded)) {
    throw new DOMException("The string is not valid base64", "InvalidCharacterError");
  }

  let output = "";

  for (const byte of decodeBase64(unpadded)) {
    output += String.fromCharCode(byte);
  }

  return output;
}

export function btoa(input: string) {
  const text = String(input);

  return encodeBase64(
    Uint8Array.from(text, (character) => {
      const unit = character.charCodeAt(0);

      if (unit > 0xff) {
        throw new DOMException(
          "The string has characters outside Latin-1",
          "InvalidCharacterError",
        );
      }

      return unit;
    }),
  );
}
