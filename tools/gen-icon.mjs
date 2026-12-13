/**
 * 生成 DouSaver 分层应用图标（background / foreground / app_icon）。
 * 无任何第三方依赖：PNG 编码基于 node:zlib 的 deflateSync 手工拼装（IHDR/IDAT/IEND + CRC32）。
 *
 * 运行：
 *   /Applications/DevEco-Studio.app/Contents/tools/node/bin/node tools/gen-icon.mjs
 */
import { deflateSync } from 'node:zlib';
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const SIZE = 1024;
const SS = 4; // 超采样倍率（4×4 降采样 → 约 1px 抗锯齿）
const SS_INV = 1 / (SS * SS);

/* ---------------------------------- PNG 编码 --------------------------------- */

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  }
  return (c ^ 0xFFFFFFFF) >>> 0;
}

function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const body = Buffer.concat([Buffer.from(type, 'latin1'), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body), 0);
  return Buffer.concat([len, body, crc]);
}

/**
 * @param {number} width 宽
 * @param {number} height 高
 * @param {Buffer} pixels 行优先像素数据（RGB 或 RGBA）
 * @param {boolean} hasAlpha 是否带 alpha 通道
 */
function encodePng(width, height, pixels, hasAlpha) {
  const channels = hasAlpha ? 4 : 3;
  const stride = width * channels;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    const dst = y * (stride + 1);
    raw[dst] = 0; // filter: None
    pixels.copy(raw, dst + 1, y * stride, y * stride + stride);
  }

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = hasAlpha ? 6 : 2; // color type: 6=RGBA, 2=RGB
  ihdr[10] = 0; // compression
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // interlace

  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0))
  ]);
}

/* ---------------------------------- 颜色工具 --------------------------------- */

const RED = [0xFE, 0x2C, 0x55];
const CYAN = [0x25, 0xF4, 0xEE];
const WHITE = [0xFF, 0xFF, 0xFF];
const BG_TOP = [0x1B, 0x14, 0x20];
const BG_BOTTOM = [0x0E, 0x0E, 0x12];
const GLOW_ALPHA_MAX = 0.12; // 光晕不透明度上限 12%

const lerp = (a, b, t) => a + (b - a) * t;
const clamp255 = (v) => (v < 0 ? 0 : v > 255 ? 255 : Math.round(v));

/* ---------------------------------- 背景绘制 --------------------------------- */

const GLOW_RADIUS = SIZE * 0.55;

function renderBackground() {
  const out = Buffer.alloc(SIZE * SIZE * 3);
  const cx = SIZE / 2;
  const cy = SIZE / 2;

  for (let y = 0; y < SIZE; y++) {
    const t = y / (SIZE - 1);
    const baseR = lerp(BG_TOP[0], BG_BOTTOM[0], t);
    const baseG = lerp(BG_TOP[1], BG_BOTTOM[1], t);
    const baseB = lerp(BG_TOP[2], BG_BOTTOM[2], t);
    const dy = (y + 0.5 - cy) / GLOW_RADIUS;
    const dy2 = dy * dy;

    for (let x = 0; x < SIZE; x++) {
      const dx = (x + 0.5 - cx) / GLOW_RADIUS;
      // 高斯衰减的红色径向光晕，中心恰好 12% 不透明度
      const a = GLOW_ALPHA_MAX * Math.exp(-2 * (dx * dx + dy2));
      const inv = 1 - a;
      const i = (y * SIZE + x) * 3;
      out[i] = clamp255(baseR * inv + RED[0] * a);
      out[i + 1] = clamp255(baseG * inv + RED[1] * a);
      out[i + 2] = clamp255(baseB * inv + RED[2] * a);
    }
  }
  return out;
}

/* ---------------------------------- 图形绘制 --------------------------------- */

// 设计空间：x 以 0 为中轴左右对称，y 从 0（箭头顶端）向下增长，单位与最终像素成比例。
const SHAFT_TOP = 0.0;
const APEX_Y = 0.700;
const SHAFT_HALF = 0.085;
const HEAD_TOP = 0.370;
const HEAD_HALF = 0.280;
const BAR_TOP = 0.795;
const BAR_BOT = 0.975;
const BAR_HALF = 0.360;
const DESIGN_HEIGHT = BAR_BOT; // 图形总高（设计单位）
const CYAN_SHIFT = 8; // 撞色层向右错位 8px

const GLYPH_PX = SIZE * 0.56; // 图形占画布居中 56%
const PX_PER_UNIT = GLYPH_PX / DESIGN_HEIGHT;
const CX = SIZE / 2;
const CY = SIZE / 2;

function inArrow(u, v) {
  if (v < SHAFT_TOP || v > APEX_Y) {
    return false;
  }
  if (v > HEAD_TOP) {
    // 箭头三角区：顶点在 APEX_Y，底部宽度收敛为 0
    const k = (APEX_Y - v) / (APEX_Y - HEAD_TOP);
    return Math.abs(u) <= HEAD_HALF * k;
  }
  return Math.abs(u) <= SHAFT_HALF;
}

function inBar(u, v) {
  if (v < BAR_TOP || v > BAR_BOT) {
    return false;
  }
  const radius = (BAR_BOT - BAR_TOP) / 2;
  const mid = (BAR_TOP + BAR_BOT) / 2;
  const straightHalf = BAR_HALF - radius;
  const dx = Math.max(0, Math.abs(u) - straightHalf);
  const dy = v - mid;
  return dx * dx + dy * dy <= radius * radius;
}

/**
 * 渲染透明底前景图层（RGBA）。
 * 叠放顺序：青色撞色箭头（右下错位 8px）→ 红色箭头 → 白色承托横条。
 */
function renderForeground() {
  const out = Buffer.alloc(SIZE * SIZE * 4); // 全透明，RGB 预乘后为 0

  const maxHalf = Math.max(SHAFT_HALF, HEAD_HALF, BAR_HALF) * PX_PER_UNIT;
  const halfHeight = (DESIGN_HEIGHT / 2) * PX_PER_UNIT;
  const x0 = Math.max(0, Math.floor(CX - maxHalf - 2));
  const x1 = Math.min(SIZE - 1, Math.ceil(CX + maxHalf + CYAN_SHIFT + 2));
  const y0 = Math.max(0, Math.floor(CY - halfHeight - 2));
  const y1 = Math.min(SIZE - 1, Math.ceil(CY + halfHeight + 2));

  const toUnitX = (px) => (px - CX) / PX_PER_UNIT;
  const toUnitY = (py) => (py - CY) / PX_PER_UNIT + DESIGN_HEIGHT / 2;
  const cyanShiftU = CYAN_SHIFT / PX_PER_UNIT;

  for (let y = y0; y <= y1; y++) {
    for (let x = x0; x <= x1; x++) {
      let covRed = 0;
      let covCyan = 0;
      let covWhite = 0;

      for (let sy = 0; sy < SS; sy++) {
        const py = y + (sy + 0.5) / SS;
        const v = toUnitY(py);
        // 横条与箭头在竖直方向不重叠，先做一次粗略剔除
        const inBarBand = v >= BAR_TOP && v <= BAR_BOT;
        const inArrowBand = v >= SHAFT_TOP && v <= APEX_Y;
        if (!inBarBand && !inArrowBand) {
          continue;
        }
        for (let sx = 0; sx < SS; sx++) {
          const px = x + (sx + 0.5) / SS;
          const u = toUnitX(px);
          if (inBarBand && inBar(u, v)) {
            covWhite++;
            continue;
          }
          if (inArrowBand) {
            if (inArrow(u, v)) {
              covRed++;
            } else if (inArrow(u - cyanShiftU, v)) {
              covCyan++;
            }
          }
        }
      }

      if (covRed === 0 && covCyan === 0 && covWhite === 0) {
        continue;
      }

      // 逐层做预乘 alpha 合成
      let r = 0;
      let g = 0;
      let b = 0;
      let a = 0;

      const ac = covCyan * SS_INV;
      if (ac > 0) {
        r = CYAN[0] * ac;
        g = CYAN[1] * ac;
        b = CYAN[2] * ac;
        a = ac;
      }

      const ar = covRed * SS_INV;
      if (ar > 0) {
        const k = 1 - ar;
        r = RED[0] * ar + r * k;
        g = RED[1] * ar + g * k;
        b = RED[2] * ar + b * k;
        a = ar + a * k;
      }

      const aw = covWhite * SS_INV;
      if (aw > 0) {
        const k = 1 - aw;
        r = 255 * aw + r * k;
        g = 255 * aw + g * k;
        b = 255 * aw + b * k;
        a = aw + a * k;
      }

      const i = (y * SIZE + x) * 4;
      if (a > 0) {
        out[i] = clamp255(r / a);
        out[i + 1] = clamp255(g / a);
        out[i + 2] = clamp255(b / a);
        out[i + 3] = clamp255(a * 255);
      }
    }
  }
  return out;
}

/* ---------------------------------- 合成 ----------------------------------- */

function composeAppIcon(background, foreground) {
  const out = Buffer.alloc(SIZE * SIZE * 3);
  for (let p = 0; p < SIZE * SIZE; p++) {
    const a = foreground[p * 4 + 3] / 255;
    const i3 = p * 3;
    if (a <= 0) {
      out[i3] = background[i3];
      out[i3 + 1] = background[i3 + 1];
      out[i3 + 2] = background[i3 + 2];
      continue;
    }
    const k = 1 - a;
    out[i3] = clamp255(foreground[p * 4] * a + background[i3] * k);
    out[i3 + 1] = clamp255(foreground[p * 4 + 1] * a + background[i3 + 1] * k);
    out[i3 + 2] = clamp255(foreground[p * 4 + 2] * a + background[i3 + 2] * k);
  }
  return out;
}

/* ---------------------------------- 主流程 ---------------------------------- */

const outDir = join(dirname(fileURLToPath(import.meta.url)), '..', 'AppScope', 'resources', 'base', 'media');

const background = renderBackground();
const foreground = renderForeground();
const appIcon = composeAppIcon(background, foreground);

const files = [
  ['background.png', encodePng(SIZE, SIZE, background, false)],
  ['foreground.png', encodePng(SIZE, SIZE, foreground, true)],
  ['app_icon.png', encodePng(SIZE, SIZE, appIcon, false)]
];

for (const [name, buf] of files) {
  const path = join(outDir, name);
  writeFileSync(path, buf);
  console.log(`${name}: ${buf.length} bytes -> ${path}`);
}
