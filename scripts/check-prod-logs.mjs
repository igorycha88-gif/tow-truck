#!/usr/bin/env node
// scripts/check-prod-logs.mjs — проверка журналов прода после деплоя (TASK-INF-008,
// PIPELINE_PROD.js → VF5/FT6). Заменяет `grep -i error`, который давал ложное WARN на
// каждом деплое из-за внутреннего шума Next.js.
//
//   ssh root@VPS "docker logs tow-truck-app --since 600s 2>&1" | node scripts/check-prod-logs.mjs
//   ssh root@VPS "zcat -f /var/log/nginx/evakuaciya-online.access.log* | tail -n 5000" \
//     | node scripts/check-prod-logs.mjs --access-log
//
// Код выхода: 0 — чисто; 1 — ошибки приложения / критичные признаки / 5xx; 2 — нет данных.

import { readFileSync } from 'node:fs';
import { classifyAccessLog, classifyAppLog, formatReport, verdict } from './lib/log-classifier.mjs';

const args = process.argv.slice(2);
const accessMode = args.includes('--access-log');
const jsonOut = args.includes('--json');

const input = readFileSync(0, 'utf8');
if (!input.trim()) {
  console.error('check-prod-logs: пустой ввод (нет данных журнала)');
  process.exit(2);
}

const app = accessMode ? null : classifyAppLog(input);
const access = accessMode ? classifyAccessLog(input) : null;
const v = verdict(app, access);

if (jsonOut) {
  console.log(JSON.stringify({ app, access, ...v }, null, 2));
} else {
  console.log(formatReport(app, access));
}
process.exit(v.clean ? 0 : 1);
