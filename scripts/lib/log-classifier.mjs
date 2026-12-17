// scripts/lib/log-classifier.mjs — классификация журналов продакшена (TASK-INF-008,
// ADR-017). Грубый `grep -i error` давал ложное WARN на каждом деплое: Next.js печатает
// «Error: Internal: NoFallbackError» при рендере 404 (сканеры), а сканеры же шлют пробы
// Server Actions. Здесь эти классы посчитаны отдельно, реальные ошибки — видны.
//
// Вход — текст `docker logs tow-truck-app` (stdout+stderr) и, отдельно, access-лог nginx.
// Чистые функции + CLI (scripts/check-prod-logs.mjs).

/** Признаки, которые нельзя игнорировать ни при каких обстоятельствах. */
const CRITICAL_RE =
  /fatal|panic|unhandled|uncaught|NOAUTH|ECONNREFUSED|ECONNRESET|EPIPE|ENOENT|out of memory|heap out of memory|\bFATAL\b/i;

/** Без привязки к конкретному ответу 404 это ошибка, а не подтверждённый шум. */
const RENDER_404_RE = /NoFallbackError/;
function redact(value) {
  return value
    .replace(/[^\s"<>]+@[^\s"<>]+/g, '[email]')
    .replace(/\+?\d(?:[ ().-]*\d){9,14}/g, '[phone]')
    .replace(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, '[ip]')
    .replace(/(bearer\s+|(?:password|token|key)=)[^\s&]+/gi, '$1[secret]');
}
/** Сканеры пробуют вызвать Server Action с мусорным id — Next.js это отклоняет сам. */
const SERVER_ACTION_PROBE_RE =
  /Server Reference ID did not match|failed-to-find-server-action|Failed to find Server Action/;

/** Строки-продолжения стека/объекта ошибки: относятся к предыдущей категории. */
const CONTINUATION_RE = /^\s+(at |code: |digest: |name: |\.\.\.|source: |service: |\}|')|^\s*\}|^\s*\]/;

export const PINO_LEVELS = { 10: 'trace', 20: 'debug', 30: 'info', 40: 'warn', 50: 'error', 60: 'fatal' };

function tryJson(line) {
  if (!line.startsWith('{')) return null;
  try {
    const obj = JSON.parse(line);
    return obj && typeof obj === 'object' ? obj : null;
  } catch {
    return null;
  }
}

/**
 * Классифицирует журнал приложения.
 * @param {string | string[] | null | undefined} text
 * @returns {{
 *   lines: number, json: number,
 *   byLevel: Record<string, number>,
 *   appErrors: Array<{ msg: string, count: number }>,
 *   critical: Array<{ line: string, count: number }>,
 *   render404: number, serverActionProbes: number, otherNoise: number,
 *   sample: { appErrors: string[], critical: string[] },
 * }}
 */
export function classifyAppLog(text) {
  const lines = Array.isArray(text) ? text : String(text ?? '').split(/\r?\n/);
  const byLevel = {};
  const errors = new Map();
  const critical = new Map();
  let json = 0;
  let render404 = 0;
  let probes = 0;
  let other = 0;
  let pending = null; // категория предыдущей строки: её продолжения не считаются заново

  for (const raw of lines) {
    const line = raw.replace(/\u001b\[[0-9;]*m/g, '').replace(/^\s*[\w.-]+\s*\|\s?/, '');
    if (!line.trim()) continue;
    const obj = tryJson(line);
    if (obj) {
      json++;
      pending = null;
      const level = Number(obj.level);
      if (Number.isFinite(level)) byLevel[level] = (byLevel[level] ?? 0) + 1;
      if (level >= 50) {
        const key = redact(String(obj.msg ?? '(без msg)'));
        errors.set(key, (errors.get(key) ?? 0) + 1);
      }
      // Текст ошибки внутри JSON-записи (поле error) — проверяем на критичные признаки.
      if (!(level >= 50) && (CRITICAL_RE.test(line) || RENDER_404_RE.test(line) || Number(obj.status) >= 500)) {
        addTruncated(critical, `{"msg":${JSON.stringify(obj.msg ?? '')} "error":…}`);
      }
      continue;
    }
    if (CRITICAL_RE.test(line) || /\blevel=(error|fatal)\b/i.test(line)) {
      addTruncated(critical, line);
      pending = 'critical';
      continue;
    }
    if (CONTINUATION_RE.test(line) && pending) {
      // продолжение стека/объекта — учтено в категории родителя
      continue;
    }
    if (RENDER_404_RE.test(line)) {
      render404++;
      addTruncated(critical, line);
      pending = 'render404';
      continue;
    }
    if (SERVER_ACTION_PROBE_RE.test(line)) {
      // Блок из двух строк («[Error: …» + «Read more: …»): считается один раз.
      if (pending !== 'probe') probes++;
      pending = 'probe';
      continue;
    }
    if (/^\s*(Error|TypeError|ReferenceError|SyntaxError|UnhandledPromiseRejection)\b/.test(line)) {
      addTruncated(critical, line);
      pending = 'critical';
      continue;
    }
    other++;
    pending = 'other';
  }

  return {
    lines: lines.filter((l) => l.trim()).length,
    json,
    byLevel,
    appErrors: [...errors].map(([msg, count]) => ({ msg, count })),
    critical: [...critical].map(([line, count]) => ({ line, count })),
    render404,
    serverActionProbes: probes,
    otherNoise: other,
  };
}

function addTruncated(map, line) {
  line = redact(line);
  const key = line.length > 200 ? `${line.slice(0, 200)}…` : line;
  map.set(key, (map.get(key) ?? 0) + 1);
}

const COMBINED_RE =
  /^(?<ip>\S+) \S+ \S+ \[(?<time>[^\]]+)\] "(?<method>[A-Z]+) (?<url>\S+)[^"]*" (?<status>\d{3}) (?<bytes>\S+)/;

/**
 * Классифицирует access-лог nginx (combined). 404/403/429/401 — сканеры, блокировки и
 * лимиты: считаются, но ошибками не являются; 5xx — ошибки.
 * @param {string | string[] | null | undefined} text
 */
export function classifyAccessLog(text) {
  const lines = Array.isArray(text) ? text : String(text ?? '').split(/\r?\n/);
  const status = {};
  const serverErrors = new Map();
  let parsed = 0;
  for (const raw of lines) {
    const m = COMBINED_RE.exec(raw);
    if (!m) continue;
    parsed++;
    const code = m.groups.status;
    status[code] = (status[code] ?? 0) + 1;
    if (code.startsWith('5')) {
      const url = redact(m.groups.url.split('?')[0]);
      const key = `${code} ${m.groups.method} ${url}`;
      serverErrors.set(key, (serverErrors.get(key) ?? 0) + 1);
    }
  }
  const sum = (prefix) => Object.entries(status).filter(([c]) => c.startsWith(prefix)).reduce((n, [, v]) => n + v, 0);
  return {
    parsed,
    status,
    '2xx': sum('2'),
    '3xx': sum('3'),
    '404': status['404'] ?? 0,
    '403': status['403'] ?? 0,
    '429': status['429'] ?? 0,
    '401': status['401'] ?? 0,
    '499': status['499'] ?? 0,
    '5xx': sum('5'),
    serverErrors: [...serverErrors].map(([line, count]) => ({ line, count })),
  };
}

/** Итог: clean — нет ошибок приложения, критичных признаков и 5xx. */
export function verdict(app, access) {
  const reasons = [];
  if (app && app.appErrors.length) reasons.push(`ошибки приложения: ${app.appErrors.reduce((n, e) => n + e.count, 0)}`);
  if (app && app.critical.length) reasons.push(`критичные признаки: ${app.critical.reduce((n, e) => n + e.count, 0)}`);
  if (access && access['5xx'] > 0) reasons.push(`5xx в nginx: ${access['5xx']}`);
  return { clean: reasons.length === 0, reasons };
}

/** Человекочитаемый отчёт (то, что печатает CLI). */
export function formatReport(app, access) {
  const out = [];
  const v = verdict(app, access);
  if (app) {
    out.push(
      `APP: строк ${app.lines} (json ${app.json}); ` +
        `ошибки приложения ${app.appErrors.reduce((n, e) => n + e.count, 0)}, ` +
        `критичные ${app.critical.reduce((n, e) => n + e.count, 0)}; ` +
        `неподтверждённый рендер 404 ${app.render404}, пробы Server Actions ${app.serverActionProbes}`,
    );
    for (const e of app.appErrors.slice(0, 5)) out.push(`   ⚠ ошибка ×${e.count}: ${e.msg}`);
    for (const e of app.critical.slice(0, 5)) out.push(`   ⛔ критичное ×${e.count}: ${e.line}`);
  }
  if (access) {
    out.push(
      `NGINX: строк ${access.parsed}; 2xx ${access['2xx']}, 3xx ${access['3xx']}, ` +
        `404 ${access['404']}, 403 ${access['403']}, 429 ${access['429']}, 401 ${access['401']}, 499 ${access['499']}, ` +
        `5xx ${access['5xx']} (404/403/429 — сканеры и лимиты, не ошибки)`,
    );
    for (const e of access.serverErrors.slice(0, 5)) out.push(`   ⛔ 5xx ×${e.count}: ${e.line}`);
  }
  out.push(v.clean ? 'VERDICT: CLEAN' : `VERDICT: ERRORS FOUND — ${v.reasons.join('; ')}`);
  return out.join('\n');
}
