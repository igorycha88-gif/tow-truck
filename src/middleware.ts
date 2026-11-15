import { NextRequest, NextResponse } from 'next/server';
import { resolveServiceParamRedirect } from '@/lib/seo/service-param-redirect';

// 301-редирект легаси-URL /?service=<slug> → посадочная (ЧТЗ_301_редирект_параметра_service).
// Причина: GSC «Вариант страницы с тегом canonical» — Google продолжает сканировать
// старые query-URL; canonical работает, но сигналы не консолидируются.
//
// ВАЖНО (BUG-001): НЕ через next.config redirects() — Next переносит исходный query
// в Location (catch-all давал redirect-loop). Здесь URL цели строится без query.
//
// Логирование: edge-runtime → pino недоступен, пишем в stdout (docker logs ловит).
// Прочие query (utm_source и т.п.) без service — не трогаем (200, как раньше).

const REDIRECT_STATUS = 301;

export function middleware(request: NextRequest): NextResponse {
  const service = request.nextUrl.searchParams.get('service');
  const target = resolveServiceParamRedirect(service);
  if (!target) return NextResponse.next();

  console.info('[service-param-redirect] 301', {
    operation: 'service_param_redirect',
    from: request.nextUrl.pathname + request.nextUrl.search,
    to: target,
    service,
  });

  return NextResponse.redirect(new URL(target, request.nextUrl.origin), REDIRECT_STATUS);
}

export const config = {
  // Только корень: все прочие маршруты middleware не касаются (ноль оверхеда).
  matcher: ['/'],
};
