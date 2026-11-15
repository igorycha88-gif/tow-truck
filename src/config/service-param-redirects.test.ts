import { describe, it, expect } from 'vitest';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { NextRequest } from 'next/server';
import nextConfig from '../../next.config.mjs';
import { catalogServiceToLanding, getServicePage } from '@/config/service-pages';
import {
  SERVICE_PARAM_REDIRECTS,
  resolveServiceParamRedirect,
} from '@/lib/seo/service-param-redirect';
import { middleware } from '@/middleware';

// Тесты 301-редиректа легаси-URL /?service=<slug> (ЧТЗ_301_редирект_параметра_service).
// Реализация — src/middleware.ts + src/lib/seo/service-param-redirect.ts.
// BUG-001 (из next.config redirects): Next переносил query в Location →
// catch-all давал redirect-loop. Здесь инвариант «цель без query» закреплён тестами.

describe('resolveServiceParamRedirect (маппинг slug → посадочная)', () => {
  it('маппинг модуля консистентен с единым источником catalogServiceToLanding', () => {
    for (const [slug, landing] of Object.entries(catalogServiceToLanding)) {
      expect(SERVICE_PARAM_REDIRECTS[slug], `нет маппинга для ${slug}`).toBe(`/${landing}`);
    }
    expect(Object.keys(SERVICE_PARAM_REDIRECTS)).toHaveLength(
      Object.keys(catalogServiceToLanding).length,
    );
  });

  it('каждый destination — существующая посадочная из реестра servicePages', () => {
    for (const destination of Object.values(SERVICE_PARAM_REDIRECTS)) {
      const slug = destination.replace(/^\//, '');
      expect(getServicePage(slug), `посадочная ${destination} не в servicePages`).toBeDefined();
    }
  });

  it('все 5 услуг из отчёта GSC покрыты', () => {
    for (const slug of ['light_vehicle', 'offroad', 'accident', 'moto', 'commercial']) {
      expect(SERVICE_PARAM_REDIRECTS[slug], `нет правила для ${slug}`).toBeDefined();
    }
  });

  it('известный slug → посадочная; неизвестный → главная (catch-all)', () => {
    expect(resolveServiceParamRedirect('moto')).toBe('/evakuaciya-mototehniki');
    expect(resolveServiceParamRedirect('unknown')).toBe('/');
    expect(resolveServiceParamRedirect('')).toBeNull();
    expect(resolveServiceParamRedirect(null)).toBeNull();
  });

  it('анти-цикл (BUG-001): цель редиректа никогда не содержит query', () => {
    const values = [...Object.keys(SERVICE_PARAM_REDIRECTS), 'unknown', 'light_vehicle', '""'];
    for (const value of values) {
      const target = resolveServiceParamRedirect(value);
      if (target !== null) {
        expect(target).not.toContain('?');
      }
    }
  });
});

function runMiddleware(url: string): Response {
  return middleware(new NextRequest(new URL(url)));
}

describe('middleware: 301 /?service= → посадочная', () => {
  it('известный slug → 301 на посадочную, Location БЕЗ query', () => {
    const res = runMiddleware('http://evakuaciya.test/?service=light_vehicle');
    expect(res.status).toBe(301);
    const location = new URL(res.headers.get('location')!);
    expect(location.pathname).toBe('/evakuator-legkovyh');
    expect(location.search).toBe('');
  });

  it('неизвестный slug → 301 на /, Location БЕЗ query (нет цикла — BUG-001)', () => {
    const res = runMiddleware('http://evakuaciya.test/?service=unknown');
    expect(res.status).toBe(301);
    const location = new URL(res.headers.get('location')!);
    expect(location.pathname).toBe('/');
    expect(location.search).toBe('');
  });

  it('без параметра service → обычный проход (не редирект)', () => {
    const res = runMiddleware('http://evakuaciya.test/?utm_source=yandex');
    expect(res.status).toBe(200);
  });

  it('главная без query → обычный проход', () => {
    const res = runMiddleware('http://evakuaciya.test/');
    expect(res.status).toBe(200);
  });
});

describe('регрессионная защита next.config (BUG-001)', () => {
  it('в redirects() НЕТ has-query правил по service (иначе redirect-loop)', async () => {
    const redirects = (nextConfig as { redirects?: () => Promise<Array<Record<string, unknown>>> })
      .redirects;
    const rules = redirects ? await redirects() : [];
    for (const rule of rules) {
      const has = rule.has as Array<Record<string, string>> | undefined;
      expect(
        has?.some((h) => h.key === 'service'),
        'запрещено: next.config redirects с has query service — использовать middleware',
      ).toBeFalsy();
    }
  });

  it('прежний редирект TASK-V3-01 (джип → лебёдка) сохранён', async () => {
    const redirects = (nextConfig as { redirects?: () => Promise<Array<Record<string, unknown>>> })
      .redirects;
    const rules = redirects ? await redirects() : [];
    const legacy = rules.find(
      (r) => r.source === '/evakuator-dzhip-s-lebedkoj',
    ) as Record<string, unknown> | undefined;
    expect(legacy).toBeDefined();
    expect(legacy!.destination).toBe('/evakuator-s-lebedkoj');
    expect(legacy!.permanent).toBe(true);
  });
});

describe('TASK-FRT-01: ссылки без ?service=', () => {
  it('Services.tsx не генерирует ссылок с ?service= (статический инвариант)', async () => {
    const source = await readFile(
      path.resolve(__dirname, '../components/sections/Services.tsx'),
      'utf-8',
    );
    expect(source, 'в разметке главной запрещены ссылки с ?service= (EV-T8)').not.toContain(
      '?service=',
    );
  });
});
