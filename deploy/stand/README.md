# Локальные стенды (проверка инфраструктурных скриптов без прода)

Стенды запускаются на рабочей машине с Docker Desktop и не трогают VPS.
Каждый проверяет скрипт из `deploy/` на реальном движке и завершается с кодом 0
только при прохождении всех проверок.

| Стенд | Что проверяет | Команда |
|---|---|---|
| `metrics-sql.sh` | После `npm run build`: PostgreSQL 16 → Next.js на 3028 → Prometheus 2.53.0, 3/1/0 кликов | `bash deploy/stand/metrics-sql.sh` |
| `blue-green-stand.sh` | `deploy/blue-green-deploy.sh`: откат по ID прежнего образа, отсутствие простоев, отказ от переключения на мёртвый порт, healthcheck, восстановление раскладки | `bash deploy/stand/blue-green-stand.sh` |
| `nginx-grafana-stand.sh` | `deploy/nginx/evakuaciya-online.conf`: Basic-авторизация nginx + сессия Grafana раздельно, WebSocket (Live) → 101 | `bash deploy/stand/nginx-grafana-stand.sh` |
| `prometheus-stand.sh` | `prometheus/*.tpl.yml`: локальный Prometheus не отбрасывает семплы по времени/дублям | `bash deploy/stand/prometheus-stand.sh` |
| `backup-restore-check.sh` | `deploy/backup/backup-db.sh`: дамп → восстановление в изолированную БД → сверка строк, отказы | `bash deploy/stand/backup-restore-check.sh` |
| `apply-hardening.sh --self-test` | `deploy/ssh/`: drop-in SSH корректен, приоритет Include, нейтрализация конфликта | `bash deploy/ssh/apply-hardening.sh --self-test` |

Для SQL и резервирования используется одноразовый `postgres:16-alpine`.
В проверке резервирования `mountpoint` заменён стендовой командой для имитации
подключения и отключения носителя.

## blue-green-stand.sh

Настоящий Docker Engine, nginx и фейковое приложение (nginx-образ отдаёт `/api/health`
той же формы, что приложение, включая поле `port`). Тег `:latest` сдвигается локальным
перетегированием, `docker pull` — no-op через shim, поэтому стенд не ходит в сеть
(нужен только локальный образ `nginx:1.24-alpine`).

Сценарии:

- Сбой дампа, несовпадение версии, HTTP 500 при исправном health и отказ reload
  на BLUE. Проверяются итоговый ID и сохранение GREEN при ошибке nginx.
- **A** — `:latest` указывает на версию с `db=down`: GREEN отклонён по health,
  работающий BLUE не тронут, тег `:rollback` → прежний образ.
- **B** — новый BLUE не стартует после остановки прежнего: восстановлен **прежний
  образ по ID** (не `:latest`), простоев трафика нет.
- **C** — вернуть прежний образ тоже нельзя: трафик остаётся на GREEN.
- **E** — перед деплоем остался только GREEN: раскладка восстановлена до переключений.
- **D** — успешный деплой: BLUE = новая версия, nginx → BLUE, Docker `healthy`.

Сбои запуска имитируются shim'ом `docker` в `PATH` скрипта (`FAIL_IF_CONTAINS`):
`docker run`, аргументы которого содержат все подстроки через `|`, завершается ошибкой.
Трафик nginx → приложение идёт внутри Docker-сети по алиасу `app-<порт>`, как на VPS
через loopback, — без проброса хост-портов в этом звене (проброс даёт одиночные 502
при старте/удалении контейнеров).

Порты стенда: `3101` (BLUE), `3103` (GREEN), `3109` (nginx) — переопределяются
переменными `BLUE_PORT`, `GREEN_PORT`, `NGINX_PORT`. При ошибках стенд печатает журнал
последнего деплоя и сбои опроса трафика.
