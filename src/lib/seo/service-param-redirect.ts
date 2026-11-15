// Разрешение 301-редиректа легаси-URL главной с параметром service
// (ЧТЗ_301_редирект_параметра_service, фикс BUG-001).
//
// Раньше правила жили в next.config.mjs → redirects(), но Next.js переносит
// исходный query в Location: catch-all превращался в redirect-loop
// /?service=unknown → /?service=unknown (curl это доказал). Теперь URL цели
// строится здесь — БЕЗ query, цикл невозможен архитектурно.
//
// Модуль чистый (без транзитивных зависимостей) — безопасен для edge-runtime
// middleware. Консистентность с каталогом услуг проверяет тест
// service-param-redirects.test.ts (инвариант: маппинг == catalogServiceToLanding).

/** Легаси-значения ?service= → канонические посадочные. Порядок: slug → path. */
export const SERVICE_PARAM_REDIRECTS: Readonly<Record<string, string>> = {
  light_vehicle: '/evakuator-legkovyh',
  moto: '/evakuaciya-mototehniki',
  accident: '/evakuator-posle-dtp',
  offroad: '/evakuator-s-lebedkoj',
  commercial: '/evakuaciya-spec-tehniki',
};

/** Цель редиректа: посадочная для известного slug, иначе главная. Query НЕ переносится. */
export function resolveServiceParamRedirect(serviceValue: string | null): string | null {
  if (!serviceValue) return null;
  return SERVICE_PARAM_REDIRECTS[serviceValue] ?? '/';
}
