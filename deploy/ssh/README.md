# SSH только по ключам (TASK-INF-003, ADR-017)

Диагностика 17.12.2026: на VPS `PasswordAuthentication yes` + `PermitRootLogin yes`,
fail2ban неактивен, за сутки ~9 000 неудачных попыток входа. Все успешные входы за
30 дней — по ключу. Пароль больше никто не использует — закрываем его.

| Файл | Назначение |
|---|---|
| `00-evakuaciya-hardening.conf` | drop-in в `/etc/ssh/sshd_config.d/` |
| `apply-hardening.sh` | диагностика, применение с автооткатом, подтверждение, самопроверка |
| `fail2ban-evakuaciya.local` | jail `sshd` для fail2ban |

## Что важно знать о приоритете (проверено `--self-test`)

В `sshd_config` действует **первое** встреченное значение. Поэтому:

- drop-in, включённый строкой `Include` в начале файла, сильнее директив ниже неё;
- директивы аутентификации, стоящие в главном конфиге **выше** `Include`, перебивают
  drop-in — `--apply` их комментирует (с отметкой) и возвращает при откате;
- среди drop-in'ов приоритет у имени `00-…`: оно опережает `50-cloud-init.conf`
  (cloud-образы прописывают там `PasswordAuthentication yes`).

## Порядок применения на VPS

1. **Заранее:** консоль провайдера доступна; второй терминал входит по ключу;
   открытая сессия не закрывается до подтверждения.
2. Диагностика (ничего не меняет; код 1 — «парольный вход возможен»):

   ```bash
   bash deploy/ssh/apply-hardening.sh --check
   ```

3. Применение с автооткатом (180 с). Обязателен активный таймер systemd;
   при его отсутствии скрипт откажется менять действующие настройки:

   ```bash
   bash deploy/ssh/apply-hardening.sh --apply
   ```

4. **В другом терминале** — новый вход по ключу:

   ```bash
   ssh -i ~/.ssh/tow_deploy_key root@178.57.218.204 'echo OK'
   ```

   Парольный вход должен быть недоступен: `ssh -o PubkeyAuthentication=no root@VPS`
   отвечает `Permission denied (publickey)`.
5. Подтвердить (отменяет автооткат):

   ```bash
   bash deploy/ssh/apply-hardening.sh --confirm
   ```

Без подтверждения через 180 секунд восстанавливается прежний drop-in (либо удаляется новый) и `sshd_config` возвращается из
резервной копии (`sshd_config.pre-evakuaciya-hardening`) — сессия при этом не рвётся:
существующие подключения не зависят от перечитывания конфига.

## fail2ban

```bash
apt-get install -y fail2ban
cp deploy/ssh/fail2ban-evakuaciya.local /etc/fail2ban/jail.d/
systemctl enable --now fail2ban && fail2ban-client status sshd
```

Разблокировка: `fail2ban-client set sshd unbanip <IP>`. Ключи jail не затрагивает —
считаются только отклонённые попытки. Если администрирование идёт с постоянных адресов,
добавьте их в `ignoreip`.

## Локальная проверка

```bash
bash deploy/ssh/apply-hardening.sh --self-test
```

Поднимает временный `sshd`-конфиг с ловушками выше/ниже `Include`, проверяет
эффективные значения (`sshd -T`), нейтрализацию и её идемпотентность. Системный
конфиг не меняет. На VPS скрипт применяется только по инструкции выше.
