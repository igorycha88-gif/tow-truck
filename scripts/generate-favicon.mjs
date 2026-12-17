#!/usr/bin/env node
// Генерирует public/favicon.ico из той же графики, что src/app/icon.tsx
// (TASK-FRT-002, ЧТЗ_Стабилизация_прода). /favicon.ico запрашивают по
// соглашению краулеры (Googlebot) и встроенные браузеры — раньше был 404.
//
//   node scripts/generate-favicon.mjs          # записать public/favicon.ico
//   node scripts/generate-favicon.mjs --check  # только сверить с файлом на диске
//
// Формат ICO с PNG-содержимым (допустим по спецификации, читают все браузеры
// и поисковые системы). Размер 32×32 рендерится теми же параметрами, что
// icon.tsx, — при желании побайтово совпадает с артефактом сборки
// .next/server/app/icon.body.

import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createElement } from 'react';
import { ImageResponse } from 'next/og.js';

// ── Дизайн: синхронно с src/app/icon.tsx (цвета из globals.css) ──────────
const BASE_SIZE = 32;
const BASE_FONT = 22;
const BASE_RADIUS = 6;
const SIZES = [16, 32, 48];

function iconElement(size) {
  const k = size / BASE_SIZE;
  return createElement(
    'div',
    {
      style: {
        width: '100%',
        height: '100%',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center',
        fontSize: Math.round(BASE_FONT * k),
        fontWeight: 800,
        color: '#ffffff',
        background: '#0f172a',
        borderRadius: Math.round(BASE_RADIUS * k),
      },
    },
    createElement('span', { style: { color: '#f97316' } }, 'Э'),
  );
}

export async function renderIconPng(size) {
  const response = new ImageResponse(iconElement(size), { width: size, height: size });
  return Buffer.from(await response.arrayBuffer());
}

/** Упаковывает PNG-буферы в ICO: ICONDIR + ICONDIRENTRY×N + данные. */
export function buildIco(images) {
  const headerSize = 6;
  const entrySize = 16;
  let offset = headerSize + entrySize * images.length;
  const header = Buffer.alloc(headerSize);
  header.writeUInt16LE(0, 0); // reserved
  header.writeUInt16LE(1, 2); // type: icon
  header.writeUInt16LE(images.length, 4);

  const entries = [];
  const data = [];
  for (const { size, png } of images) {
    const entry = Buffer.alloc(entrySize);
    entry.writeUInt8(size >= 256 ? 0 : size, 0); // width
    entry.writeUInt8(size >= 256 ? 0 : size, 1); // height
    entry.writeUInt8(0, 2); // color count
    entry.writeUInt8(0, 3); // reserved
    entry.writeUInt16LE(1, 4); // planes
    entry.writeUInt16LE(32, 6); // bits per pixel
    entry.writeUInt32LE(png.length, 8); // bytes in resource
    entry.writeUInt32LE(offset, 12); // offset
    entries.push(entry);
    data.push(png);
    offset += png.length;
  }
  return Buffer.concat([header, ...entries, ...data]);
}

export async function buildFavicon() {
  const images = [];
  for (const size of SIZES) {
    images.push({ size, png: await renderIconPng(size) });
  }
  return buildIco(images);
}

const isDirectRun =
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isDirectRun) {
  const target = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'public', 'favicon.ico');
  const ico = await buildFavicon();
  if (process.argv.includes('--check')) {
    const current = await readFile(target).catch(() => null);
    const same = current && current.equals(ico);
    console.log(same ? `favicon.ico OK (${ico.length} bytes, совпадает)` : 'favicon.ico ОТЛИЧАЕТСЯ от дизайна icon.tsx — перегенерируйте');
    process.exit(same ? 0 : 1);
  }
  await mkdir(path.dirname(target), { recursive: true });
  await writeFile(target, ico);
  console.log(`favicon.ico записан: ${target} (${ico.length} bytes, размеры ${SIZES.join('/')})`);
}
