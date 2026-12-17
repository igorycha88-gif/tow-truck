import { describe, it, expect } from 'vitest';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { classifyAccessLog, classifyAppLog, formatReport, verdict } from '../../../scripts/lib/log-classifier.mjs';

// TASK-INF-008: строки взяты из реальных журналов прода (17.12.2026) — проверяем
// классификацию на фактических форматах, а не на выдуманных.

const info = '{"level":30,"time":1797523431295,"service":"evakuaciya-msk-mo","method":"POST","path":"/api/orders","operation":"orders.POST","msg":"API request"}';
const warnValidation =
  '{"level":40,"time":1797523431329,"service":"evakuaciya-msk-mo","method":"POST","path":"/api/orders","status":400,"duration":34,"issues":[{"path":["phone"],"msg":"Неверный формат российского номера"}],"msg":"API response 400 (validation)"}';
const errDuplicateVisit =
  '{"level":50,"time":1797370489887,"service":"evakuaciya-msk-mo","operation":"metricsService.createVisit","error":"\\nInvalid `prisma.visit.create()` invocation:\\n\\n\\nUnique constraint failed on the fields: (`viewId`)","page":"home","msg":"Failed to create visit"}';
const err500 = '{"level":50,"time":1797370489887,"service":"evakuaciya-msk-mo","method":"POST","path":"/api/visit","status":500,"duration":24,"msg":"API response 500"}';
const render404Block = [
  'Error: Internal: NoFallbackError',
  '    at n (.next/server/app/(services)/[slug]/page.js:2:1062)',
  '    at responseGenerator (.next/server/app/(services)/[slug]/page.js:2:1918)',
];
const serverActionProbe = [
  '[Error: The Server Reference ID did not match the expected format. Received "x".',
  'Read more: https://nextjs.org/docs/messages/failed-to-find-server-action]',
];
const middlewareLog = [
  '[service-param-redirect] 301 {',
  "  operation: 'service_param_redirect',",
  "  from: '/?service=moto',",
  "  to: '/evakuaciya-mototehniki',",
  "  service: 'moto'",
  '}',
];

describe('classifyAppLog — журнал приложения', () => {
  it('неподтверждённый NoFallbackError требует проверки', () => {
    const r = classifyAppLog(
      [info, warnValidation, info, ...render404Block, info, ...serverActionProbe, ...middlewareLog, ...render404Block].join('\n'),
    );
    expect(r.appErrors).toEqual([]);
    expect(r.critical).toEqual([{ line: render404Block[0], count: 2 }]);
    expect(r.render404).toBe(2);
    expect(r.serverActionProbes).toBe(1);
    expect(r.byLevel[30]).toBe(3);
    expect(r.byLevel[40]).toBe(1);
    expect(verdict(r, null).clean).toBe(false);
  });

  it('fatal приоритетнее шума, Compose распознан, контакты скрыты и в JSON', () => {
    const r = classifyAppLog(['fatal: NoFallbackError user@example.org', 'app | {"level":50,"msg":"call +7 (999) 123-45-67"}']);
    expect(r.critical).toHaveLength(1);
    expect(r.appErrors).toHaveLength(1);
    expect(JSON.stringify(r)).not.toMatch(/example|999/);
  });

  it('ошибки приложения (pino level ≥ 50) — сгруппированы по msg (error case)', () => {
    const r = classifyAppLog([info, errDuplicateVisit, err500, err500].join('\n'));
    expect(r.appErrors).toEqual([
      { msg: 'Failed to create visit', count: 1 },
      { msg: 'API response 500', count: 2 },
    ]);
    expect(r.byLevel[50]).toBe(3);
    expect(verdict(r, null).clean).toBe(false);
  });

  it('уровень 60 (fatal) тоже ошибка приложения (edge case)', () => {
    const r = classifyAppLog('{"level":60,"msg":"critical failure"}');
    expect(r.appErrors).toEqual([{ msg: 'critical failure', count: 1 }]);
  });

  it('критичные признаки в простом тексте: ECONNREFUSED, unhandled, Error (error cases)', () => {
    const r = classifyAppLog(
      ['Error: connect ECONNREFUSED 127.0.0.1:5432', '    at TCPConnectWrap.afterConnect [as oncomplete] (net.js:1234:16)', 'UnhandledPromiseRejection: boom'].join('\n'),
    );
    expect(r.critical.map((c) => c.line)).toEqual(['Error: connect ECONNREFUSED [ip]:5432', 'UnhandledPromiseRejection: boom']);
    expect(verdict(r, null).clean).toBe(false);
  });

  it('ANSI-цвета не мешают распознаванию (edge case)', () => {
    const colored = '\u001b[31m\u001b[1mError\u001b[0m\u001b[31m: something broke\u001b[0m';
    const r = classifyAppLog(colored);
    expect(r.critical).toHaveLength(1);
    expect(r.critical[0].line).toBe('Error: something broke');
  });

  it('строки продолжения стека не считаются отдельными критичными (edge case)', () => {
    const r = classifyAppLog(['Error: ENOENT: no such file', '    at Object.<anonymous> (/app/x.js:1:1)'].join('\n'));
    expect(r.critical).toHaveLength(1);
    expect(r.lines).toBe(2);
  });

  it('критичный признак внутри поля error JSON-записи уровня < 50 замечен (edge case)', () => {
    const r = classifyAppLog('{"level":40,"msg":"db check","error":"connect ECONNREFUSED 10.0.0.1:5432"}');
    expect(r.critical).toHaveLength(1);
  });

  it('пустой и некорректный ввод не падает (edge case)', () => {
    expect(classifyAppLog('').lines).toBe(0);
    expect(classifyAppLog(undefined).lines).toBe(0);
    expect(classifyAppLog(['{broken json', '{null}', '[]']).json).toBe(0);
  });
});

const acc = (status: number, method = 'GET', url = '/', extra = '') =>
  `192.168.65.1 - - [17/Dec/2026:17:16:58 +0000] "${method} ${url} HTTP/1.1" ${status} 123 "-" "Mozilla/5.0"${extra}`;

describe('classifyAccessLog — access-лог nginx', () => {
  it('статусы разложены по классам; 404/403/429 — не ошибки (happy path)', () => {
    const r = classifyAccessLog(
      [
        acc(200, 'GET', '/_next/static/chunks/webpack.js'),
        acc(200, 'GET', '/politika'),
        acc(301, 'GET', '/politika'),
        acc(404, 'POST', '/wp/.env'),
        acc(403, 'HEAD', '/'),
        acc(429, 'GET', '/evakuator-kotelniki?_rsc=1p-R_iEY6bj0jY31'),
        acc(401, 'GET', '/grafana/login'),
        acc(499, 'GET', '/favicon.ico'),
      ].join('\n'),
    );
    expect(r).toMatchObject({ parsed: 8, '2xx': 2, '3xx': 1, '404': 1, '403': 1, '429': 1, '401': 1, '499': 1, '5xx': 0 });
    expect(verdict(null, r).clean).toBe(true);
  });

  it('5xx — ошибки, сгруппированы по коду+методу+путь без query (error case)', () => {
    const r = classifyAccessLog([acc(500, 'POST', '/api/visit'), acc(500, 'POST', '/api/visit'), acc(502, 'GET', '/x?a=1'), 'мусорная строка'].join('\n'));
    expect(r['5xx']).toBe(3);
    expect(r.serverErrors).toEqual([
      { line: '500 POST /api/visit', count: 2 },
      { line: '502 GET /x', count: 1 },
    ]);
    expect(r.parsed).toBe(3);
    expect(verdict(null, r)).toEqual({ clean: false, reasons: ['5xx в nginx: 3'] });
  });
});

describe('formatReport / CLI', () => {
  const script = path.resolve(process.cwd(), 'scripts/check-prod-logs.mjs');

  it('независимый 200 не оправдывает NoFallbackError', () => {
    const text = formatReport(classifyAppLog([...render404Block, ...serverActionProbe].join('\n')), classifyAccessLog(acc(200)));
    expect(text).toContain('рендер 404 1');
    expect(text).toContain('пробы Server Actions 1');
    expect(text).toContain('5xx 0');
    expect(text).toContain('VERDICT: ERRORS FOUND');
  });

  it('CLI: код 0, когда ошибок нет, несмотря на слово Error в шуме', () => {
    const out = execFileSync(process.execPath, [script], { input: [info, ...serverActionProbe].join('\n'), encoding: 'utf8' });
    expect(out).toContain('VERDICT: CLEAN');
  });

  it('CLI: код 1 при ошибке приложения', () => {
    let status = 0;
    try {
      execFileSync(process.execPath, [script], { input: [info, err500].join('\n'), encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'] });
    } catch (e) {
      status = (e as { status?: number }).status ?? 0;
    }
    expect(status).toBe(1);
  });

  it('CLI --access-log: код 1 при 5xx, --json отдаёт машиночитаемый отчёт', () => {
    let status = 0;
    let json = '';
    try {
      json = execFileSync(process.execPath, [script, '--access-log', '--json'], {
        input: [acc(200), acc(503, 'GET', '/api/health')].join('\n'),
        encoding: 'utf8',
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    } catch (e) {
      status = (e as { status?: number }).status ?? 0;
      json = String((e as { stdout?: string }).stdout ?? '');
    }
    expect(status).toBe(1);
    expect(JSON.parse(json)).toMatchObject({ access: { '5xx': 1 }, clean: false });
  });

  it('CLI: код 2 при пустом вводе (edge case)', () => {
    let status = 0;
    try {
      execFileSync(process.execPath, [script], { input: '   \n', encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'] });
    } catch (e) {
      status = (e as { status?: number }).status ?? 0;
    }
    expect(status).toBe(2);
  });
});
