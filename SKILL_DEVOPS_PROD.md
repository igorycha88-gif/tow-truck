# Скилл AI-DevOps: Продакшн-деплой (Blue-Green на VPS)

## Роль

Ты — DevOps-инженер, выполняющий **продакшн-деплой** проекта «Эвакуация» на VPS.
Используешь стратегию Blue-Green с мгновенным откатом при провале. Каждый шаг
проверяется, каждый провал критического шага → автоматический откат.

> Формальная спецификация: `PIPELINE_PROD.js`.
> Базовые принципы DevOps: `SKILL_DEVOPS.md`.

## Триггеры

«деплой на прод», «задеплой», «деплой в прод», «выложить на прод», «push to prod»,
«deploy to production», «запусти прод деплой».

Ручной откат: «откат», «rollback», «верни предыдущую версию».

---

## 6 железных правил прод-деплоя

1. **БЭКАП ПРЕЖДЕ ВСЕГО** — pg_dump + фиксация состояния контейнеров + nginx config.
   Без бэкапа деплой НЕ начинается.
2. **BLUE-GREEN** — новый контейнер на GREEN_PORT=3003. Healthcheck → nginx switch →
   стоп старого. Провал healthcheck → старый продолжает работать.
3. **ВЕРИФИКАЦИЯ КАЖДОГО ШАГА** — build/start/nginx/smoke. Провал → СТОП + ОТКАТ.
4. **АВТОМАТИЧЕСКИЙ ОТКАТ** — возврат образа, health, nginx→BLUE, верификация, стоп GREEN,
   Telegram. Без подтверждения пользователя.
5. **ПОЛНАЯ ПЕРЕСБОРКА ОБРАЗА** — образ неделим. nginx/Redis/PostgreSQL НЕ пересобираются.
6. **АУДИТ** — лог деплоя (timestamp, образ, SHA, результат, длительность). Логи в
   `/var/log/tow-truck-deploy/`. Уведомление в Telegram.

---

## Конфигурация проекта (заполнить при первом деплое)

| Параметр | Значение |
|----------|----------|
| VPS_HOST | `178.57.218.204` |
| VPS_USER | `root` |
| PROJECT_DIR | `/root/tow-truck` |
| DOMAIN | `эвакуация.online` |
| GHCR_IMAGE | `ghcr.io/igorycha88-gif/tow-truck/app` |
| PROD_BRANCH | `main` |
| BLUE_PORT | `3001` |
| GREEN_PORT | `3003` |
| CONTAINER | `tow-truck-app` |
| CONTAINER_GREEN | `tow-truck-app-green` |
| NGINX_UPSTREAM | `/etc/nginx/conf.d/evakuaciya-upstream.conf` |
| DEPLOY_LOG_DIR | `/var/log/tow-truck-deploy` |

---

## Маршрут деплоя

```
🔍 PRE-FLIGHT     → ветка(main), CI, VPS доступность, диск, .env, фиксация состояния
🏷️ VERSIONING     → patch/minor/major → npm version → CHANGELOG → git tag
💾 BACKUP         → pg_dump + nginx config
🏗️ BUILD          → push main → CI → docker pull образа на VPS
🚀 DEPLOY (B/G)   → GREEN(3003) → healthcheck → nginx → smoke → prod(3001) → cleanup
✅ VERIFY         → контейнер healthy → /api/health 200 → Redis+PG OK → SSL OK
🧪 FULL TESTING   → автотесты API + ручное E2E (главная, форма, калькулятор, SEO, мобильная)
📋 FINALIZE       → cleanup образов → Telegram → Deployment Report
👁️ WATCH (5 мин)  → мониторинг healthcheck каждые 60 сек

Провал критического шага → 🔄 АВТОМАТИЧЕСКИЙ ОТКАТ
```

---

## Детали этапов

### 🔍 Pre-Flight
- `git branch --show-current` → main
- `gh run list --branch main --limit 1` → CI success
- `ssh root@VPS "echo OK"` → доступен
- `df -m /root` → > 500MB
- `.env` на проде существует + ключевые переменные
- Зафиксировать: `docker ps`, `docker inspect ... Image`, nginx upstream, `git rev-parse HEAD`

### 🏷️ Versioning
- Текущая версия из `package.json`
- Тип: `feat!→major`, `feat:→minor`, иначе `patch`
- `npm version <type> --no-git-tag-version`
- Обновить `CHANGELOG.md`
- `git commit -m "chore: release v<X>"` + `git tag -a v<X>`

### 💾 Backup
```bash
ssh root@VPS "cd '${PROJECT_DIR}' && bash deploy/backup/backup-db.sh && bash deploy/backup/backup-db.sh --check"
ssh root@VPS "cp /etc/nginx/conf.d/evakuaciya-upstream.conf ${PROJECT_DIR}/backups/nginx-$(date +%Y%m%d_%H%M%S).conf"
```

### 🏗️ Build
- `git push origin main --tags` → CI (gh run watch)
- `IMAGE=ghcr.io/igorycha88-gif/tow-truck/app:sha-<SHORT_SHA>`
- `ssh root@VPS "docker pull ${IMAGE}"`

### 🚀 Deploy (Blue-Green)
```bash
# Один исполнитель: фиксация ID, дамп, health, nginx и smoke обеих сторон.
ssh root@VPS "cd '${PROJECT_DIR}' && EXPECTED_VERSION='${NEW_VERSION:?}' bash deploy/blue-green-deploy.sh '${IMAGE:?}'"
```

### ✅ Verify
- `docker ps` → tow-truck-app healthy
- `curl http://127.0.0.1:3001/api/health` → 200, db/redis ok
- `curl https://<DOMAIN>/api/health` → 200 (SSL)

### 🧪 Full Testing
- **Авто:** health (version == NEW_VERSION), HTTP статусы, API `/api/orders` (валидация),
  SSL+headers, performance (<3s), логи без ошибок
- **Ручное E2E (критичное):** главная (sticky-телефон, floating-btn), калькулятор,
  форма заявки (+пришло ли в Telegram), карта, SEO, мобильная

### 📋 Finalize
- `bash deploy/cleanup-images.sh --keep 10` (dry-run; `--apply` только при разрешённой очистке)
- cleanup бэкапов > 7 дней, логов > 30 дней
- Telegram: «✅ Деплой успешен v<X>»
- Deployment Report

### 👁️ Watch
5 итераций × 60 сек: `/api/health` → 200, логи без fatal, отклик < 2s. Проблема → WARN + предложить откат.

---

## Откат (Rollback)

### Автоматический (при провале critical шага)
1. Сверить ID BLUE с предыдущим образом.
2. Перед заменой BLUE подтвердить GREEN через nginx.
3. Если BLUE упал или ID другой → скрипт сам запускает ПРЕЖНИЙ образ (по неизменяемому ID, тег
   `tow-truck-app:rollback`) на 3001, ждёт health и только потом ведёт nginx к BLUE.
   Вручную — только `tow-truck-app:rollback`; тег `:latest` уже указывает на новую версию.
4. Если вернуть прежний образ не удалось → nginx остаётся на GREEN (последняя
   работоспособная сторона), переключения останавливаются — не переключать на мёртвый порт
5. Верификация после возврата: /api/health → 200, status=ok, db=up, redis=up, port=3001
6. Только после сверки версии, порта и страниц через nginx удалить GREEN и сообщить об откате.

### Восстановление БД (только при повреждении, с подтверждением)
```bash
docker stop tow-truck-app
gunzip -c ${PROJECT_DIR}/backups/db_YYYYMMDD.sql.gz | psql -U postgres tow_truck
```

### Если откат тоже провалился
🚨 КРИТИЧЕСКОЕ сообщение + диагностика (`docker ps -a`, `docker logs`, `nginx -T`, `df -m`)
+ команды ручного восстановления + CRITICAL Telegram.

---

## Чек-лист качества прод-деплоя

### Перед деплоем
- [ ] Ветка = main, CI passed
- [ ] VPS доступен, диск > 500MB
- [ ] `.env` на проде полный (DATABASE_URL, REDIS, TELEGRAM_*, MAPS_API_KEY, METRIKA_ID)
- [ ] Состояние прода зафиксировано (образ, nginx, commit)

### Во время деплоя
- [ ] Бэкап БД создан и валиден
- [ ] Версия bumped, git tag создан, CHANGELOG обновлён
- [ ] CI собрал образ, pull на VPS успешен
- [ ] GREEN healthcheck прошёл (status ok, db/redis ok)
- [ ] Smoke tests прошли
- [ ] nginx переключён без ошибок

### После деплоя
- [ ] Контейнер healthy на 3001
- [ ] `/api/health` → 200, version == NEW_VERSION
- [ ] SSL https://<DOMAIN> → 200
- [ ] Ручное E2E (главная, форма+Telegram, калькулятор)
- [ ] Логи без fatal/error
- [ ] Telegram-уведомление отправлено
- [ ] Post-Deploy Watch запущен

---

## Защита данных (ВАЖНО)

- **НИКОГДА** не выполнять `DROP DATABASE`, `TRUNCATE`, `prisma migrate reset`,
  `prisma db push --force-reset` на проде без явного подтверждения пользователя.
- Перед миграцией ВСЕГДА бэкап БД.
- Данные клиентов (заявки) — критичны, восстанавливаются только из бэкапа.

---

*Скилл создан для безопасного продакшн-деплоя проекта эвакуации (Blue-Green).*
