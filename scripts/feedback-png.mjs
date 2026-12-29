import { crc32, inflateSync } from 'node:zlib';

const signature = Buffer.from('89504e470d0a1a0a', 'hex');
const depths = { 0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16] };
const channels = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };
const adam7 = [
  [0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4],
  [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2],
];

function check(valid) {
  if (!valid) throw new Error('Invalid PNG');
}

function paeth(left, up, corner) {
  const a = Math.abs(up - corner);
  const b = Math.abs(left - corner);
  const c = Math.abs(left + up - 2 * corner);
  if (a <= b && a <= c) return left;
  return b <= c ? up : corner;
}

function checkIndices(row, prior, filter, width, bits, palette) {
  for (let i = 0; i < row.length; i++) {
    const left = row[i - 1] ?? 0;
    const up = prior?.[i] ?? 0;
    if (filter === 1) row[i] += left;
    if (filter === 2) row[i] += up;
    if (filter === 3) row[i] += (left + up) >> 1;
    if (filter === 4) row[i] += paeth(left, up, prior?.[i - 1] ?? 0);
  }
  for (let pixel = 0; pixel < width; pixel++) {
    const bit = pixel * bits;
    const value = row[bit >> 3] >> (8 - bits - bit % 8);
    check((value & ((1 << bits) - 1)) < palette);
  }
}

function validatePixels(header, compressed, palette) {
  const width = header.readUInt32BE();
  const height = header.readUInt32BE(4);
  const bits = header[8] * channels[header[9]];
  check(width && height && width * height <= 64 * 1024 ** 2);
  const rows = [];
  let size = 0;
  for (const [x, y, dx, dy] of header[12] ? adam7 : [[0, 0, 1, 1]]) {
    if (x >= width || y >= height) continue;
    const columns = Math.ceil((width - x) / dx);
    const stride = 1 + Math.ceil(columns * bits / 8);
    const count = Math.ceil((height - y) / dy);
    rows.push({ stride, count, columns });
    size += stride * count;
  }
  check(size <= 128 * 1024 ** 2);
  const { engine, buffer } = inflateSync(compressed, { maxOutputLength: size, info: true });
  check(engine.bytesWritten === compressed.length && buffer.length === size);
  let offset = 0;
  for (const { stride, count, columns } of rows) {
    let prior;
    for (let i = 0; i < count; i++, offset += stride) {
      check(buffer[offset] <= 4);
      if (header[9] === 3 && palette < 2 ** bits) {
        const row = buffer.subarray(offset + 1, offset + stride);
        checkIndices(row, prior, buffer[offset], columns, bits, palette);
        prior = row;
      }
    }
  }
}

export function sanitizePng(encoded) {
  const bytes = Buffer.from(encoded, 'base64');
  check(bytes.toString('base64') === encoded && bytes.subarray(0, 8).equals(signature));
  const clean = Buffer.alloc(bytes.length);
  signature.copy(clean);
  let written = 8;
  let header;
  let palette = 0;
  let transparent = false;
  let endedData = false;
  const compressed = Buffer.alloc(bytes.length);
  let length = 0;
  let startedData = false;
  for (let offset = 8; offset < bytes.length;) {
    const size = bytes.readUInt32BE(offset);
    const end = offset + 12 + size;
    check(end <= bytes.length);
    const type = bytes.toString('latin1', offset + 4, offset + 8);
    const data = bytes.subarray(offset + 8, end - 4);
    check(crc32(bytes.subarray(offset + 4, end - 4)) === bytes.readUInt32BE(end - 4));
    if (startedData && type !== 'IDAT') endedData = true;
    if (offset === 8) {
      check(type === 'IHDR' && size === 13 && depths[data[9]]?.includes(data[8]));
      check(data[10] === 0 && data[11] === 0 && data[12] <= 1);
      header = data;
    } else if (type === 'PLTE') {
      check(!palette && !transparent && !startedData && ![0, 4].includes(header[9]));
      check(size && size <= 768 && size % 3 === 0);
      palette = size / 3;
      if (header[9] === 3) check(palette <= 2 ** header[8]);
    } else if (type === 'tRNS') {
      check(!transparent && !startedData && size > 0);
      if (header[9] === 3) {
        check(size <= palette);
      } else {
        check(size === ({ 0: 2, 2: 6 })[header[9]]);
        for (let i = 0; i < size; i += 2) check(data.readUInt16BE(i) < 2 ** header[8]);
      }
      transparent = true;
    } else if (type === 'IDAT') {
      check(!endedData && (header[9] !== 3 || palette));
      startedData = true;
      length += data.copy(compressed, length);
    } else if (type === 'IEND') {
      check(size === 0 && end === bytes.length && length);
      validatePixels(header, compressed.subarray(0, length), palette);
      written += bytes.copy(clean, written, offset, end);
      return clean.toString('base64', 0, written);
    } else {
      check(/^[a-z][A-Za-z][A-Z][A-Za-z]$/.test(type));
      offset = end;
      continue;
    }
    written += bytes.copy(clean, written, offset, end);
    offset = end;
  }
  throw new Error('Missing PNG end');
}
