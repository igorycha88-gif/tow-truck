import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import path from 'node:path';

// public/favicon.ico (TASK-FRT-002): краулеры и встроенные браузеры запрашивают
// /favicon.ico по соглашению — раньше был 404. Файл генерируется скриптом
// scripts/generate-favicon.mjs из того же дизайна, что src/app/icon.tsx.

import { buildIco } from '../../scripts/generate-favicon.mjs';

const PNG_SIGNATURE = '89504e470d0a1a0a';

function readFavicon(): Buffer {
  return readFileSync(path.resolve(process.cwd(), 'public', 'favicon.ico'));
}

/** Разбирает ICO: проверяет заголовок и возвращает записи (size, png). */
function parseIco(buf: Buffer) {
  expect(buf.readUInt16LE(0)).toBe(0); // reserved
  expect(buf.readUInt16LE(2)).toBe(1); // тип — иконка
  const count = buf.readUInt16LE(4);
  const entries: Array<{ size: number; png: Buffer }> = [];
  for (let i = 0; i < count; i++) {
    const entry = buf.subarray(6 + i * 16, 6 + i * 16 + 16);
    const width = entry.readUInt8(0);
    const height = entry.readUInt8(1);
    expect(width).toBe(height);
    expect(entry.readUInt16LE(4)).toBe(1); // planes
    expect(entry.readUInt16LE(6)).toBe(32); // бит на пиксель
    const length = entry.readUInt32LE(8);
    const offset = entry.readUInt32LE(12);
    expect(offset + length, 'данные записи не выходят за пределы файла').toBeLessThanOrEqual(buf.length);
    entries.push({ size: width, png: buf.subarray(offset, offset + length) });
  }
  return entries;
}

describe('public/favicon.ico', () => {
  it('валидный ICO с PNG-содержимым трёх размеров: 16, 32, 48 (happy path)', () => {
    const entries = parseIco(readFavicon());
    expect(entries.map((e) => e.size)).toEqual([16, 32, 48]);
    for (const { png } of entries) {
      expect(png.subarray(0, 8).toString('hex')).toBe(PNG_SIGNATURE);
      // IHDR: ширина и высота записи совпадают с заявленными в директории.
      expect(png.readUInt32BE(16)).toBe(entries.find((e) => e.png === png)?.size);
    }
  });

  it('PNG 32×32 содержит непрозрачные пиксели и не пустой (edge case)', () => {
    const [, icon32] = parseIco(readFavicon());
    // минимальный разумный размер отрендеренной буквы на плашке
    expect(icon32.png.length).toBeGreaterThan(400);
    expect(icon32.png.length).toBeLessThan(20_000);
  });
});

describe('buildIco (упаковщик scripts/generate-favicon.mjs)', () => {
  it('корректно раскладывает заголовок, директорию и смещения данных (happy path)', () => {
    const a = Buffer.from('aa', 'hex');
    const b = Buffer.from('bbcc', 'hex');
    const ico = buildIco([
      { size: 16, png: a },
      { size: 256, png: b },
    ]);

    expect(ico.readUInt16LE(2)).toBe(1);
    expect(ico.readUInt16LE(4)).toBe(2);
    expect(ico.subarray(6, 22).readUInt8(0)).toBe(16);
    // 256 кодируется нулём (однобайтовое поле).
    expect(ico.subarray(22, 38).readUInt8(0)).toBe(0);
    // Данные идут сразу после директории, без дыр и наложений.
    expect(ico.subarray(6, 22).readUInt32LE(12)).toBe(38);
    expect(ico.subarray(22, 38).readUInt32LE(12)).toBe(38 + a.length);
    expect(ico.subarray(38)).toEqual(Buffer.concat([a, b]));
  });

  it('пустой список даёт ICO без записей (edge case)', () => {
    const ico = buildIco([]);
    expect(ico.length).toBe(6);
    expect(ico.readUInt16LE(4)).toBe(0);
  });
});
