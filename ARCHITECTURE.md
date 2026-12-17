# Архитектура проекта «Эвакуация (Москва и МО)»

> Документ ведёт Архитектор. Обновляется при архитектурных изменениях.
> Техстек и обоснование: [`TECH_STACK.md`](./TECH_STACK.md).

---

## 1. Обзор

Production-ready сайт услуг эвакуатора в Москве и МО. Lead-gen сервис с фокусом на:
скорость (LCP < 2.5s), мобильный опыт, локальное SEO, максимизацию лидов
(звонки + заявки → Telegram оператору).

**Архитектурный паттерн:** монолит Next.js 15 (App Router) fullstack — UI + API + services
в едином кодбейсе. Без микросервисов (overkill для масштаба).

---

## 2. Слои

```
┌──────────────────────────────────────────────────────────┐
│  VISITOR (mobile-first, RU)                              │
└────────────────────────┬─────────────────────────────────┘
                         │ HTTPS
┌────────────────────────▼─────────────────────────────────┐
│  NGINX (reverse proxy, SSL, Blue-Green upstream switch)  │
│  └─ /grafana → Grafana (reverse proxy)                   │
└────────────────────────┬─────────────────────────────────┘
                         │ :3001 (prod) / :3003 (green)
┌────────────────────────▼─────────────────────────────────┐
│  NEXT.JS APP (App Router, RSC)                           │
│  ├─ (public)/   — страницы (SSR/SSG)                     │
│  ├─ api/        — Route Handlers (orders, health, metrics)│
│  ├─ components/ — UI (Server/Client Components)          │
│  ├─ lib/        — prisma, redis, logger, telegram, utils │
│  ├─ services/   — бизнес-логика (orders, notify, metrics)│
│  └─ config/     — каталог услуг/цен/отзывов/зон (TS)     │
└───┬──────────────┬──────────────┬──────────────┬─────────┘
    │              │              │              │
┌───▼────┐   ┌────▼────┐   ┌─────▼─────┐  ┌─────▼──────┐
│Postgres│   │  Redis  │   │ Telegram  │  │ Yandex     │
│(заявки,│   │(rate-lim│   │ Bot API   │  │ Maps/Метр. │
│метрики)│   │         │   │           │  │            │
└────────┘   └─────────┘   └───────────┘  └────────────┘
    ▲
    │ SQL queries
┌───┴─────────────┐
│  GRAFANA        │
│  (порт 3000)    │
│  Business dash  │
└─────────────────┘
```

---

## 3. Поток заявки (ключевой сценарий)

```
1. Клиент заполняет форму (имя, телефон, локация, тип услуги)
2. React Hook Form + Zod валидируют на клиенте (RU телефон)
3. POST /api/orders (rate-limited: 3/час с IP через Redis)
4. ordersService.createOrder() → PostgreSQL (Order, status=NEW, number=PG sequence)
5. notifyService.notifyNewOrder() → параллельно: Telegram + email (Яндекс SMTP,
   все получатели из NOTIFY_EMAIL, см. src/lib/mailer.ts)
   Читаемый номер заявки: ГГГГММДД-N по Москве (ADR-013, src/lib/orderNumber.ts) —
   в теме письма, Telegram, ответе API и UI.
6. Клиент видит «Заявка принята, перезвоним»
7. Логирование на каждом шаге (pino, маскирование телефона)
```

---

## 4. Хранение контента (БЕЗ админки)

| Тип | Хранилище | Обоснование |
|-----|-----------|-------------|
| Заявки | PostgreSQL (`Order`) | Долговечность, аналитика, страховка Telegram |
| Услуги/прайс | `src/config/services.ts` | Без админки, git-управление, типобезопасно |
| Отзывы | `src/config/reviews.ts` | Контролируется, без спама |
| Зоны покрытия | `src/config/areas.ts` | Карты + список |
| FAQ | `src/config/faq.ts` | SEO long-tail |

> При росте — можно вынести контент в БД + админку. Сейчас config проще.

---

## 5. Модель данных (Prisma)

```prisma
model Order {
  id          String   @id @default(cuid())
  name        String
  phone       String
  location    String
  serviceType String         // light_vehicle, moto, commercial, offroad, accident, fuel
  status      String   @default("NEW")  // NEW, CALLED, DONE, CANCELLED
  source      String   @default("website")
  ip          String?
  utm         Json?
  createdAt   DateTime @default(now())
  updatedAt   DateTime @updatedAt

  @@index([status])
  @@index([createdAt])
}
```

> Расширяется по мере необходимости (Review, ServiceArea — при переходе к БД-контенту).

---

## 6. Компонентная стратегия (Server vs Client)

| Тип | Component | Причина |
|-----|-----------|---------|
| Server (по умолчанию) | страницы, секции контента, услуги, отзывы, цены | SEO, минимум JS |
| Client | формы (OrderForm), калькулятор (интерактив), карта, бургер-меню | state, события |

---

## 7. SEO-архитектура

- **SSR/SSG** для всех публичных страниц (App Router)
- `generateMetadata` на каждой странице (title, description, OG)
- **schema.org (ADR-015):** сквозной граф в layout — Organization + WebSite +
  LocalBusiness/AutoWrecker (честный адрес, geo только из ENV, без aggregateRating);
  на главной — каталог Service; на посадочной — один @graph: WebPage + Service +
  FAQPage + BreadcrumbList (URL — только канонические, без параметров)
- `app/sitemap.ts` (только индексируемые; `lastmod` из `src/config/seo-dates.ts`) +
  `app/robots.txt/route.ts` (ASCII/Punycode, `Clean-param`, без `Host`)
- **Канонический URL (ADR-015):** `src/lib/seo/url.ts` — `siteOrigin()`/
  `absoluteUrl()` (Punycode), единственный способ строить абсолютные URL
- **Перелинковка (ADR-015):** `src/config/seo-links.ts` — единый источник ссылок
  главной (блок `Coverage`) и подвала; глубина ≤ 3 кликов — BFS-тест
  `src/lib/seo/link-graph.test.ts`
- Семантический HTML, `alt` у всех изображений
- Yandex.Метрика: инлайн-сниппет в layout + hit при SPA-переходах
  (`MetrikaRouteTracker`)
- **Гео-посадочные (ADR-003):** `src/config/geo/` — данные локаций (районы
  Москвы ВАО/ЮАО/ЮВАО + города МО ≤30 км по направлениям В/ЮВ/Ю) → композер →
  `ServicePageConfig` → объединённый реестр `landingPages` (роут, sitemap,
  перелинковка через хабы направлений; анти-дорвей тесты уникальности)
- **IndexNow (ADR-015):** ключ `INDEXNOW_KEY` (ENV), файл
  `public/<ключ>.txt`, отправка изменённых URL в финале прод-деплоя

---

## 8. Развёртывание

| Среда | Ветка | Стратегия | Порт |
|-------|-------|-----------|------|
| dev | `dev` | Полная пересборка контейнеров (`docker-compose.dev.yml`) | 3000 |
| prod | `main` | Blue-Green (образ из GHCR, `docker-compose.yml`) | 3001/3003 |

CI: GitHub Actions → lint, test, build → push образа в GHCR.
Подробнее: `PIPELINE.js` (dev), `PIPELINE_PROD.js` (prod).

---

## 9. Безопасность и соответствие

- Валидация входов (Zod) на API и в формах
- Валидация RU телефона (libphonenumber-js)
- Rate-limit публичного API (Redis, 3/час с IP)
- **152-ФЗ:** чекбокс согласия на ПД + страница Политики
- Маскирование ПД в логах (pino redact: phone)
- Секреты только в `.env`
- HTTPS only (Nginx SSL)

---

## 10. Мониторинг и метрики

### 10.1 Grafana Dashboard
- **Доступ:** `https://эвакуация.online/grafana` (reverse proxy через Nginx)
- **Аутентификация:** Базовая (admin/кастомный пароль)
- **Данные:** PostgreSQL datasource plugin (прямой доступ к БД)

### 10.2 Бизнес-метрики
| Метрика | Источник | Описание |
|---------|----------|----------|
| Посетители | `Visit` (ADR-002, уникальные IP) | Реальные визиты на сайт (не только заявки) |
| Заявки | `Order.status` | Количество по статусам (NEW, CALLED, DONE, CANCELLED) |
| Клики по номеру | `ClickEvent` (ADR-001) | Логирование кликов на CTA |
| Боты (люди vs боты) | `BotVisit` (ADR-016, nginx-логи) | Посещения поисковыми ботами: имя, вендор, страницы |

### 10.3 Архитектура мониторинга
```
┌─────────────┐    ┌─────────────┐    ┌─────────────┐
│   Grafana   │───▶│ PostgreSQL  │    │ Next.js App │
│  (порт 3000)│    │  (порт 5432)│◀───│   (API)     │
└─────────────┘    └─────────────┘    └─────────────┘
       ▲
       │ HTTPS
┌─────────────┐
│   Nginx     │
│ /grafana    │
└─────────────┘
```

### 10.4 Новые компоненты
- **Visit** — таблица трекинга визитов (ADR-002): ip, userAgent, page, referer, city, createdAt
- **ClickEvent** — события трекинга: eventType (`click_phone` | `service_click`), page,
  service, referer, city, ip, userAgent, createdAt
- **VisitTracker / ClickEventsTracker** — Client Components (beacon-метрики;
  клики ловятся делегированно на document: `a[href^="tel:"]` и `[data-service]`,
  debounce 5 с — ADR-012 мониторинга, ЧТЗ «Полные бизнес-метрики»)
- **lib/geo.ts** — GeoLite2 (geoip-lite, офлайн) IP → город; **lib/referer.ts** —
  источник сессии (host | (direct)); **lib/client-tracking.ts** — источник сессии
  из document.referrer (1 раз за сессию браузера)
- **metricsService** — агрегация метрик (для API /api/metrics)
- **promMetricsService** — /metrics/tracking: + business_phone_clicks_12h,
  business_phone_clicks_event (семпл на клик с unix-мс), business_referral_sources_24h,
  business_geo_visitors_24h, business_service_clicks_24h
- **BotVisit** (ADR-016) — посещения ботами: nginx access-лог → python-шиппер
  (cron 5 мин, VPS) → PostgreSQL; дашборд `bots-monitoring.json` (люди vs боты,
  вендоры yandex/google/bing, журнал страниц обхода); IP маскируется (152-ФЗ)

> Подробности: ADR-001, ADR-002, ЧТЗ_Графана_Бизнес_метрики.md,
> ЧТЗ_Трекинг_посетителей_и_часовой_график.md,
> ЧТЗ_Сайт_эвакуация_online_Полные_Бизнес_Метрики.md

---

## 11. Журнал архитектурных решений (ADR)

> Раздел заполняется Архитектором при принятии решений.

- **ADR-001:** Интеграция Grafana для бизнес-метрик (2026-08-10)
- **ADR-002:** Трекинг посетителей сайта — модель Visit + POST /api/visit + часовой график (2026-08-14)
- **ADR-016:** Мониторинг посещений поисковыми ботами — nginx-логи → BotVisit →
  дашборд Grafana «Боты и люди» (2026-11-11)
- **ADR-017:** Надёжность прода — идемпотентный `/api/visit` по уникальному `Visit.viewId`, откат деплоя по неизменяемому ID образа, healthcheck, ежедневный бэкап БД, локальный сбор метрик без событийной метрики (`adr/ADR-017-Production-Reliability.md`).
- **ADR-018:** Защита при частичных отказах релиза, бэкапа и SSH (`adr/ADR-018-Release-Guards.md`).
- **ADR-003:** Гео-посадочные SEO-страницы — data-driven модуль `src/config/geo/`:
  районы Москвы (ВАО/ЮАО/ЮВАО) + города МО ≤30 км, хабы направлений,
  объединённый реестр `landingPages` (2026-08-25)

---

## 11. Статус

- **Текущая фаза:** MVP главной страницы реализован (Hero, Услуги, Преимущества,
  Схема работы, Форма заявки, Контакты, sticky-header + floating-call)
- **Реализовано:** инициализация Next.js 15 проекта, Prisma `Order`, API
  `/api/orders` (валидация Zod + rate-limit Redis + Telegram/email-нотификация
  с graceful fallback), `/api/health`, SEO (metadata, LocalBusiness JSON-LD,
  sitemap, robots), Docker dev-окружение, автотесты (Vitest) + E2E (Playwright)
- **Бизнес-метрики (ADR-001):** **Grafana** (docker-compose, ПУТЬ `/grafana`,
  PostgreSQL datasource, базовая аутентификация), модель `ClickEvent`, API
  `POST /api/click-event` + `GET /api/metrics`, `PhoneClickTracker` в Hero/
  Contacts/FloatingCallBtn/Header (посетители, заявки, клики)
- **Следующий шаг:** деплой dev-окружения (полная пересборка контейнеров)
- **Версия:** `0.3.4`
