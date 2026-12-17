#!/usr/bin/env bash
# deploy/ssh/apply-hardening.sh — переводит SSH на вход только по ключам
# (TASK-INF-003, ADR-017; drop-in 00-evakuaciya-hardening.conf).
#
#   apply-hardening.sh --check      диагностика: что действует сейчас, что мешает
#   apply-hardening.sh --apply      применить с АВТООТКАТОМ: без подтверждения новым входом
#                                   по ключу в течение REVERT_AFTER секунд всё вернётся
#   apply-hardening.sh --confirm    подтвердить (после успешного входа по ключу): отменить откат
#   apply-hardening.sh --self-test  локальная проверка без изменений в системе (sshd -t / sshd -T)
#
# ВАЖНО о приоритете (проверено --self-test на реальном sshd): действует ПЕРВОЕ значение,
# поэтому drop-in, включённый строкой Include в начале sshd_config, сильнее директив,
# стоящих ниже. Угрозу представляют только директивы аутентификации ВЫШЕ строки Include —
# их apply нейтрализует (комментирует с отметкой) и возвращает при откате. Среди drop-in'ов
# приоритет у имени 00-… (алфавит): оно опережает 50-cloud-init.conf с его PasswordAuthentication yes.
#
# Защита от потери доступа: до --apply нужны (1) открытая сессия, (2) второй вход по ключу,
# (3) доступ к консоли провайдера. Откат срабатывает сам, даже если сессия потеряна.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DROPIN_SRC="${DROPIN_SRC:-$HERE/00-evakuaciya-hardening.conf}"
SSH_DIR="${SSH_DIR:-/etc/ssh}"
SSHD_CONFIG="${SSHD_CONFIG:-$SSH_DIR/sshd_config}"
DROPIN_DIR="${DROPIN_DIR:-$SSH_DIR/sshd_config.d}"
DROPIN_DST="$DROPIN_DIR/00-evakuaciya-hardening.conf"
CONFIG_BACKUP="${SSHD_CONFIG}.pre-evakuaciya-hardening"
REVERT_AFTER="${REVERT_AFTER:-180}"
REVERT_UNIT="evakuaciya-ssh-revert"
SSHD_SERVICE="${SSHD_SERVICE:-ssh}"     # Ubuntu: ssh; на других системах — sshd
MARK="evakuaciya-hardening:"
EXPECTED="PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes"
# Директивы главного конфига, способные перебить drop-in (строки без отступа = вне Match).
CONFLICT_RE='^(PasswordAuthentication|PermitRootLogin|KbdInteractiveAuthentication|ChallengeResponseAuthentication)[[:space:]]+'

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "ОТКАЗ: $*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
effective_in() {
  sshd -T -f "$2" | awk -v k="$1" 'tolower($1)==tolower(k) {
    print k, ($2=="without-password" ? "prohibit-password" : $2)
  }'
}
effective() { effective_in "$1" "$SSHD_CONFIG"; }

schedule_revert() {
  have systemd-run && have systemctl || return 1
  systemd-run --unit "$REVERT_UNIT" --on-active="${REVERT_AFTER}s" \
    --timer-property=AccuracySec=1s /bin/sh -ec '
      cp -p "$1" "$2"
      if [ -f "$1.dropin" ]; then cp -p "$1.dropin" "$3"; else rm -f "$3"; fi
      systemctl reload "$4"
    ' revert "$CONFIG_BACKUP" "$SSHD_CONFIG" "$DROPIN_DST" "$SSHD_SERVICE" &&
    systemctl is-active --quiet "${REVERT_UNIT}.timer"
}

# Комментирует директивы аутентификации главного конфига, стоящие ВЫШЕ строки Include
# (только они способны перебить drop-in). Строки без отступа = вне блоков Match.
# Резервная копия — .bak; идемпотентна.
neutralize_main_config() { # $1 файл
  local f="$1" inc
  cp -p "$f" "$f.bak"
  sed -i.ev -E "s/^# ${MARK}(${CONFLICT_RE}.*)\$/\\1/" "$f" && rm -f "$f.ev"
  inc="$(grep -nE '^[[:space:]]*Include[[:space:]]' "$f" | head -n 1 | cut -d: -f1)"
  awk -v re="$CONFLICT_RE" '$0 ~ re {print NR}' "$f" | sort -rn | while read -r n; do
    if [ -z "$inc" ] || [ "$n" -lt "$inc" ]; then
      sed -i.ev "${n}s|^|# ${MARK}|" "$f" && rm -f "$f.ev"
    fi
  done
}

self_test() { # без изменений в системе
  local tmp rc=0 want got
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/evk-ssh-selftest.XXXXXX")"
  ssh-keygen -q -t ed25519 -N '' -f "$tmp/hostkey"
  chmod 600 "$tmp/hostkey"
  # Include не переносит пробелов в пути (репозиторий может лежать в каталоге с пробелами):
  # drop-in копируется во временный каталог.
  cp "$DROPIN_SRC" "$tmp/hardening.conf"
  chmod 644 "$tmp/hardening.conf"

  # 1. Чистый главный конфиг + drop-in → целевые значения.
  printf 'Include %s\nPort 2222\nHostKey %s\n' "$tmp/hardening.conf" "$tmp/hostkey" > "$tmp/clean.conf"
  while IFS= read -r want; do
    got="$(effective_in "${want%% *}" "$tmp/clean.conf")"
    if [ "$got" = "$want" ]; then log "чистый конфиг: ${got}"; else log "РАСХОЖДЕНИЕ (чистый конфиг): ожидалось «${want}», получено «${got:-(нет)}»"; rc=1; fi
  done <<<"$EXPECTED"

  # 2. Явное «yes» НИЖЕ Include — drop-in сильнее (нейтрализация не нужна).
  printf 'Include %s\nPort 2222\nHostKey %s\nPasswordAuthentication yes\nPermitRootLogin yes\n' "$tmp/hardening.conf" "$tmp/hostkey" > "$tmp/after.conf"
  got="$(effective_in PasswordAuthentication "$tmp/after.conf")"
  if [ "$got" = "PasswordAuthentication no" ]; then log "директива ниже Include не перебивает drop-in: ${got}"; else log "РАСХОЖДЕНИЕ: директива ниже Include перебила drop-in (${got:-(нет)}) — логика apply устарела"; rc=1; fi

  # 3. Явное «yes» ВЫШЕ Include — перебивает drop-in; после нейтрализации — целевые значения.
  printf 'PasswordAuthentication yes\nPermitRootLogin yes\nInclude %s\nHostKey %s\nKbdInteractiveAuthentication yes\nMatch User testuser\n  PasswordAuthentication yes\n' \
    "$tmp/hardening.conf" "$tmp/hostkey" > "$tmp/before.conf"
  got="$(effective_in PasswordAuthentication "$tmp/before.conf")"
  if [ "$got" = "PasswordAuthentication yes" ]; then log "директива выше Include перебивает drop-in — требуется нейтрализация"; else log "ВНИМАНИЕ:_semантика изменилась (${got:-(нет)})"; fi
  cp "$tmp/before.conf" "$tmp/fixed.conf"
  neutralize_main_config "$tmp/fixed.conf"
  while IFS= read -r want; do
    got="$(effective_in "${want%% *}" "$tmp/fixed.conf")"
    if [ "$got" = "$want" ]; then log "после нейтрализации: ${got}"; else log "РАСХОЖДЕНИЕ (после нейтрализации): ожидалось «${want}», получено «${got:-(нет)}»"; rc=1; fi
  done <<<"$EXPECTED"
  neutralize_main_config "$tmp/fixed.conf"
  if [ "$(grep -c "^# ${MARK}" "$tmp/fixed.conf")" = "2" ]; then log "нейтрализация идемпотентна: отмечены ровно 2 строки выше Include"; else log "ОШИБКА: число отмеченных строк $(grep -c "^# ${MARK}" "$tmp/fixed.conf") (ожидалось 2)"; rc=1; fi
  if grep -qE '^KbdInteractiveAuthentication yes' "$tmp/fixed.conf" && grep -qE '^  PasswordAuthentication yes' "$tmp/fixed.conf"; then
    log "строки ниже Include и внутри Match не затронуты"
  else log "ОШИБКА: затронуты строки ниже Include или внутри Match"; rc=1; fi
  if sshd -t -f "$tmp/fixed.conf" 2>"$tmp/err"; then log "sshd -t: итоговый конфиг валиден"; else log "sshd -t: ОШИБКА: $(head -c 300 "$tmp/err")"; rc=1; fi
  if (systemd-run(){ return 1; }; systemctl(){ return 0; }; schedule_revert); then rc=1; else log "отказ systemd-run блокирует применение"; fi
  if (systemd-run(){ return 0; }; systemctl(){ return 1; }; schedule_revert); then rc=1; else log "неактивный таймер блокирует применение"; fi
  rm -rf "$tmp"
  if [ "$rc" = 0 ]; then log "SELF-TEST OK"; else log "SELF-TEST FAILED"; fi
  return "$rc"
}

check() {
  log "Диагностика (без изменений)"
  [ "$(id -u)" = 0 ] && log "запущено от root" || log "ВНИМАНИЕ: не root — часть проверок недоступна"
  log "эффективные значения сейчас:"
  local want ok=1
  while IFS= read -r want; do
    log "  $(effective "${want%% *}" || true)"
    [ "$(effective "${want%% *}" || true)" = "$want" ] || ok=0
  done <<<"$EXPECTED"
  if [ -s /root/.ssh/authorized_keys ]; then
    log "ключи root (отпечатки):"
    ssh-keygen -lf /root/.ssh/authorized_keys 2>/dev/null | sed 's/^/    /' || cut -d' ' -f3 /root/.ssh/authorized_keys | sed 's/^/    /'
  else
    log "ОПАСНО: у root нет авторизованных ключей — после отключения пароля вход будет невозможен"
    ok=0
  fi
  log "открытые сессии: $(who 2>/dev/null | wc -l | tr -d ' ') (нужна минимум одна живая)"
  log "drop-in'ы в ${DROPIN_DIR}:"; ls -1 "$DROPIN_DIR" 2>/dev/null | sed 's/^/    /' || log "    (каталог отсутствует)"
  if grep -qE '^\s*Include\s' "$SSHD_CONFIG" 2>/dev/null; then
    log "Include sshd_config.d в главном конфиге есть"
  else
    log "ВНИМАНИЕ: в ${SSHD_CONFIG} нет Include — drop-in не подхватится; добавьте строку «Include ${DROPIN_DIR}/*.conf»"
  fi
  local conflicts
  conflicts="$(grep -cE "$CONFLICT_RE" "$SSHD_CONFIG" 2>/dev/null || true)"
  log "директив аутентификации в главном конфиге: ${conflicts:-0} (стоящие выше Include будут закомментированы с отметкой «${MARK}»)"
  have fail2ban-client && log "fail2ban: $(fail2ban-client status sshd 2>/dev/null | grep -E 'Currently banned' | tr -s ' ' || echo 'jail sshd не настроен')" || log "fail2ban не установлен (см. fail2ban-evakuaciya.local)"
  if [ "$ok" = 1 ]; then log "ИТОГ: SSH уже переведён на ключи"; return 0; fi
  log "ИТОГ: парольный вход возможен. Применение: $0 --apply (после проверки консоли провайдера и второго входа по ключу)"
  return 1
}

apply() {
  [ "$(id -u)" = 0 ] || die "запуск от root"
  have sshd || die "sshd не найден"
  [ -s /root/.ssh/authorized_keys ] || die "у root нет авторизованных ключей"
  [ -s "$DROPIN_SRC" ] || die "нет файла ${DROPIN_SRC}"
  [ -f "$SSHD_CONFIG" ] || die "нет ${SSHD_CONFIG}"
  grep -qE '^\s*Include\s' "$SSHD_CONFIG" || die "в ${SSHD_CONFIG} нет Include — добавьте первой строкой «Include ${DROPIN_DIR}/*.conf» и повторите"
  [ "$(who 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] || log "ВНИМАНИЕ: открытых сессий не видно — держите консоль провайдера под рукой"
  [[ "$REVERT_AFTER" =~ ^[1-9][0-9]+$ ]] && [ "$REVERT_AFTER" -ge 60 ] || die "таймаут отката — от 60 секунд"
  have systemctl && have systemd-run || die "нет systemd для автоотката"
  if systemctl is-active --quiet "$REVERT_UNIT.timer" "$REVERT_UNIT.service"; then die "уже есть незавершённое применение"; fi
  cp -p "$SSHD_CONFIG" "$CONFIG_BACKUP"
  if [ -f "$DROPIN_DST" ]; then cp -p "$DROPIN_DST" "$CONFIG_BACKUP.dropin"; else rm -f "$CONFIG_BACKUP.dropin"; fi
  schedule_revert || die "активный таймер автоотката не подтверждён; SSH не изменён"
  log "автооткат запланирован через ${REVERT_AFTER} с"
  mkdir -p "$DROPIN_DIR"
  install -m 644 -o root -g root "$DROPIN_SRC" "$DROPIN_DST"
  neutralize_main_config "$SSHD_CONFIG"
  if ! sshd -t; then
    if [ -f "$CONFIG_BACKUP.dropin" ]; then cp -p "$CONFIG_BACKUP.dropin" "$DROPIN_DST"; else rm -f "$DROPIN_DST"; fi
    cp -p "$CONFIG_BACKUP" "$SSHD_CONFIG"
    die "sshd -t не прошёл — изменения отменены"
  fi
  local want ok=1
  while IFS= read -r want; do
    [ "$(effective "${want%% *}")" = "$want" ] || { log "РАСХОЖДЕНИЕ: $(effective "${want%% *}") (ожидалось: ${want}) — проверьте Match-блоки и прочие drop-in'ы"; ok=0; }
  done <<<"$EXPECTED"
  [ "$ok" = 1 ] || { log "эффективный конфиг не соответствует целевому; автооткат вернёт прежний"; exit 1; }
  systemctl is-active --quiet "$REVERT_UNIT.timer" || die "таймер не активен"
  systemctl reload "$SSHD_SERVICE" || die "reload sshd не удался"
  log "ПРИМЕНЕНО. В ДРУГОМ терминале откройте новый вход по ключу:  ssh -i <ключ> root@<VPS>"
  log "и подтвердите: $0 --confirm   (иначе через ${REVERT_AFTER} с конфиг вернётся сам)"
}

confirm() {
  if systemctl is-active --quiet "$REVERT_UNIT.timer"; then
    local expected
    while IFS= read -r expected; do
      [ "$(effective "${expected%% *}")" = "$expected" ] || die "конфигурация не соответствует целевой"
    done <<<"$EXPECTED"
    systemctl stop "${REVERT_UNIT}.timer" || die "не удалось отменить автооткат"
    systemctl reset-failed "${REVERT_UNIT}.service" "${REVERT_UNIT}.timer" 2>/dev/null || true
    log "автооткат отменён — новый конфиг SSH сохранён (резервная копия прежнего: ${CONFIG_BACKUP})"
  else
    log "запланированного отката нет"
  fi
  local want
  while IFS= read -r want; do log "  $(effective "${want%% *}")"; done <<<"$EXPECTED"
}

case "${1:---check}" in
  --check) if check; then exit 0; else exit 1; fi ;;
  --apply) apply ;;
  --confirm) confirm ;;
  --self-test) self_test ;;
  -h|--help) sed -n '2,18p' "$0" ;;
  *) die "неизвестный режим: $1 (--check | --apply | --confirm | --self-test)" ;;
esac
