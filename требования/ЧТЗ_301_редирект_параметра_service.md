# ЧТЗ — 301-редирект URL с параметром `?service=` на посадочные страницы

- **Дата:** 15.11.2026
- **Маршрут:** Аналитик → Разработчик → Тестировщик → DevOps (стандартный)
- **Тип:** Малая задача (раздел 6 AGENTS.md — упрощённое ЧТЗ)

## 1. Проблема

Google Search Console (отчёт «Вариант страницы с тегом canonical», 5 URL) показывает
неиндексируемые URL вида:

- `https://эвакуация.online/?service=light_vehicle`
- `https://эвакуация.online/?service=offroad`
- `https://эвакуация.online/?service=accident`
- `https://эвакуация.online/?service=moto`
- `https://эвакуация.online/?service=commercial`

**Причины:**
- До ЭПИК-4 карточки услуг на главной ссылались на `/?service=<slug>#order`
  (fallback остался в `src/components/sections/Services.tsx:35`).
- Старые URL остались в индексе/кеше Google и внешних ссылках; Google продолжает их
  сканировать (последний краул — 08.11.2026).
- Функциональности на `?service=` в коде больше нет: форма заявки убрана
  (конверсия по tel:), параметр из URL никто не читает.
- Canonical на этих URL корректно указывает на `/` (статус GSC информационный), но
  «шум» в отчёте сохранится месяцами, а SEO-сигналы не консолидируются.

## 2. Решение (утверждено владельцем)

**301-редирект** (permanent) всех запросов `/` с query-параметром `service`:

| Значение `?service=` | Редирект на (единый источник: `catalogServiceToLanding`) |
|---|---|
| `light_vehicle` | `/evakuator-legkovyh` |
| `moto` | `/evakuaciya-mototehniki` |
| `accident` | `/evakuator-posle-dtp` |
| `offroad` | `/evakuator-s-lebedkoj` |
| `commercial` | `/evakuaciya-spec-tehniki` |
| любое иное значение / без значения | `/` |

Реализация — **middleware** `src/middleware.ts` (matcher: только `/`) + чистый модуль
маппинга `src/lib/seo/service-param-redirect.ts`.

> **Изменение по итогам тестирования (BUG-001):** изначально правила задекларированы
> в `next.config.mjs → redirects()` c `has: type: 'query'`, но smoke-тест выявил:
> Next.js переносит исходный query в Location — catch-all правило `?service=* → /`
> давало **redirect-loop** (`/?service=unknown` → `/?service=unknown`). Декларативные
> redirects не умеют сбрасывать query. Решение перенесено в middleware, где URL цели
> строится явно без query (цикл невозможен архитектурно). В `next.config.mjs` оставлен
> регрессионный комментарий + тест-инвариант «запрещено has-query по service».

## 3. Задачи

- **TASK-BCK-01:** `src/middleware.ts` — 301 на посадочную по `?service=` (matcher `/`),
  логирование в stdout (edge: pino недоступен); `src/lib/seo/service-param-redirect.ts` —
  чистый маппинг slug → посадочная.
- **TASK-BCK-02:** Vitest `src/config/service-param-redirects.test.ts`: маппинг ==
  `catalogServiceToLanding`; destinations существуют в `servicePages`; catch-all;
  анти-цикл инвариант (цель без query); middleware юнит-тесты (301/200/Location);
  регрессионная защита next.config (запрет has-query service); сохранность
  джип-редиректа TASK-V3-01.
- **TASK-FRT-01:** Убрать fallback `/?service=<slug>#order` в
  `src/components/sections/Services.tsx:35`: все услуги обязаны иметь посадочную;
  при её отсутствии — ссылка на `/#order` (без query-параметра), чтобы не плодить
  новые `?service=` URL.

## 4. Критерии приёмки

1. `curl -sI 'https://эвакуация.online/?service=light_vehicle'` → `301` +
   `Location: /evakuator-legkovyh` (аналогично для всех 5). ✅ smoke 15.11.2026
2. `curl -sI 'https://эвакуация.online/?service=unknown'` → `301` + `Location: /`
   (без query — цикла нет). ✅ smoke 15.11.2026
3. `https://эвакуация.online/` без параметра → `200`, без редиректа. ✅
4. Прежний редирект `/evakuator-dzhip-s-lebedkoj` → `/evakuator-s-lebedkoj` работает. ✅
5. `https://эвакуация.online/` HTML без внутренних ссылок с `?service=`. ✅ (0 вхождений)
6. `npm run test && npm run lint && npx tsc --noEmit` — зелёные. ✅ (707 passed)
7. Тесты покрывают: полный маппинг 5 услуг, catch-all, сохранность прежних правил,
   существование destinations в реестре посадочных, анти-цикл инвариант. ✅

## 5. Файлы

| Файл | Изменение |
|---|---|
| `src/middleware.ts` | НОВЫЙ: 301 `/?service=` → посадочная (matcher `/`) |
| `src/lib/seo/service-param-redirect.ts` | НОВЫЙ: чистый маппинг slug → посадочная |
| `next.config.mjs` | Регрессионный комментарий (запрет has-query service) |
| `src/config/service-param-redirects.test.ts` | НОВЫЙ: 12 автотестов |
| `src/components/sections/Services.tsx` | убрать `?service=` fallback |

**Не затрагивается:** БД, API, архитектура, robots.txt (Clean-param для Яндекса уже
настроен), sitemap.

## 6. После деплоя (владельцу)

В GSC «Проверка URL» → запросить переиндексацию 5 URL из отчёта. Статус сменится на
«Страница с редиректом», отчёт очистится после пересканирования.
