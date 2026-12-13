const width = 640;
const height = 320;
const left = 64;
const right = 618;
const top = 24;
const bottom = 278;

type Color = readonly [number, number, number];
const background: Color = [15, 23, 42];
const grid: Color = [42, 55, 75];
const axis: Color = [115, 135, 158];
const lineColor: Color = [63, 209, 179];
const textColor: Color = [181, 197, 213];

const digits: Record<string, string[]> = {
  '0': ['111', '101', '101', '101', '111'],
  '1': ['010', '110', '010', '010', '111'],
  '2': ['111', '001', '111', '100', '111'],
  '3': ['111', '001', '111', '001', '111'],
  '4': ['101', '101', '111', '001', '001'],
  '5': ['111', '100', '111', '001', '111'],
  '6': ['111', '100', '111', '101', '111'],
  '7': ['111', '001', '010', '010', '010'],
  '8': ['111', '101', '111', '101', '111'],
  '9': ['111', '101', '111', '001', '111'],
  '-': ['000', '000', '111', '000', '000'],
  '.': ['000', '000', '000', '000', '010'],
  'k': ['100', '101', '110', '101', '101'],
  'm': ['000', '110', '111', '101', '101'],
};

function crc32(data: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of data) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1));
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function chunk(name: string, data: Uint8Array): Uint8Array {
  const result = new Uint8Array(data.length + 12);
  const view = new DataView(result.buffer);
  view.setUint32(0, data.length);
  for (let i = 0; i < 4; i++) result[i + 4] = name.charCodeAt(i);
  result.set(data, 8);
  view.setUint32(data.length + 8, crc32(result.subarray(4, data.length + 8)));
  return result;
}

function label(value: number): string {
  const magnitude = Math.abs(value);
  const divisor = magnitude >= 1_000_000 ? 1_000_000 : magnitude >= 1000 ? 1000 : 1;
  const suffix = divisor === 1_000_000 ? 'm' : divisor === 1000 ? 'k' : '';
  const scaled = value / divisor;
  return `${Number(scaled.toFixed(divisor === 1 ? 2 : 1))}${suffix}`;
}

export async function growthChart(points: number[]): Promise<Blob> {
  const pixels = new Uint8Array(width * height * 4);
  function pixel(x: number, y: number, color: Color) {
    x = Math.round(x); y = Math.round(y);
    if (x < 0 || x >= width || y < 0 || y >= height) return;
    const offset = (y * width + x) * 4;
    pixels[offset] = color[0]; pixels[offset + 1] = color[1];
    pixels[offset + 2] = color[2]; pixels[offset + 3] = 255;
  }
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) pixel(x, y, background);
  function line(x1: number, y1: number, x2: number, y2: number, color: Color, thickness = 1) {
    const steps = Math.max(Math.abs(Math.round(x2 - x1)), Math.abs(Math.round(y2 - y1)), 1);
    for (let i = 0; i <= steps; i++) {
      const x = x1 + (x2 - x1) * i / steps;
      const y = y1 + (y2 - y1) * i / steps;
      for (let dy = 0; dy < thickness; dy++) pixel(x, y + dy, color);
    }
  }
  function text(value: string, x: number, y: number) {
    for (const char of value) {
      const rows = digits[char];
      if (rows) for (let row = 0; row < 5; row++) for (let col = 0; col < 3; col++) {
        if (rows[row][col] === '1') for (let dy = 0; dy < 2; dy++) for (let dx = 0; dx < 2; dx++) pixel(x + col * 2 + dx, y + row * 2 + dy, textColor);
      }
      x += 8;
    }
  }
  let low = 0, high = 0;
  for (const value of points) if (Number.isFinite(value)) { low = Math.min(low, value); high = Math.max(high, value); }
  if (low === high) high = low + 1;
  for (let i = 0; i <= 4; i++) {
    const y = top + (bottom - top) * i / 4;
    line(left, y, right, y, grid);
    const tick = label(high - (high - low) * i / 4);
    text(tick, Math.max(2, left - tick.length * 8 - 8), y - 5);
  }
  line(left, top, left, bottom, axis);
  line(left, bottom, right, bottom, axis);
  let previous: [number, number] | undefined;
  const plotted: [number, number][] = [];
  for (let i = 0; i < points.length; i++) {
    const value = points[i];
    if (!Number.isFinite(value)) { previous = undefined; continue; }
    const x = points.length === 1 ? (left + right) / 2 : left + (right - left) * i / (points.length - 1);
    const y = bottom - (bottom - top) * (value - low) / (high - low);
    if (previous) line(previous[0], previous[1], x, y, lineColor, 2);
    previous = [x, y];
    plotted.push(previous);
  }
  const stride = Math.max(1, Math.ceil(plotted.length / 30));
  for (let i = 0; i < plotted.length; i++) if (i % stride === 0 || i === plotted.length - 1) {
    const [x, y] = plotted[i];
    for (let dy = -3; dy <= 3; dy++) for (let dx = -3; dx <= 3; dx++) if (dx * dx + dy * dy <= 9) pixel(x + dx, y + dy, lineColor);
  }
  const raw = new Uint8Array(height * (width * 4 + 1));
  for (let y = 0; y < height; y++) raw.set(pixels.subarray(y * width * 4, (y + 1) * width * 4), y * (width * 4 + 1) + 1);
  const compressed = new Uint8Array(await new Response(new Blob([raw]).stream().pipeThrough(new CompressionStream('deflate'))).arrayBuffer());
  const header = new Uint8Array(13);
  const headerView = new DataView(header.buffer);
  headerView.setUint32(0, width); headerView.setUint32(4, height);
  header[8] = 8; header[9] = 6;
  return new Blob([
    new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk('IHDR', header), chunk('IDAT', compressed), chunk('IEND', new Uint8Array()),
  ], { type: 'image/png' });
}
