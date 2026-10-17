#!/usr/bin/env bash
# Консистентная резервная копия семейного облака Nextcloud AIO по правилу 3-2-1 (эпизод 26).
#   копия 1: рабочие данные (NEXTCLOUD_DATADIR)
#   копия 2: репозиторий BorgBackup на внешнем накопителе (BACKUP_DIR/borg), шифрование AES-256 (repokey-blake2), инкрементально
#   копия 3: синхронизация зашифрованного репозитория в облако через rclone (RCLONE_REMOTE), если задан
# Порядок: режим обслуживания Nextcloud -> дамп PostgreSQL -> borg create -> режим обслуживания выкл -> prune 14 дней -> rclone.
#
# ВАЖНО:
#   * BORG_PASSPHRASE храните отдельно от копии: потеряна фраза = копия не открывается;
#   * проверяйте копию восстановлением (borg extract на тестовой папке). Копия не проверена = копии нет;
#   * имена контейнеров, пользователь и база PostgreSQL заданы в .env (по умолчанию значения Nextcloud AIO), сверьте со своей версией;
#   * у самого Nextcloud AIO есть встроенный бэкап (тоже на Borg) в интерфейсе: этот скрипт дополняет его, а не заменяет.
# Расписание (cron, ночью, от root): 30 3 * * * /opt/nextcloud/backup-3-2-1.sh >> /var/log/nextcloud-backup.log 2>&1
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/.env" ] && set -a && . "$SCRIPT_DIR/.env" && set +a

NEXTCLOUD_DATADIR="${NEXTCLOUD_DATADIR:-/srv/nextcloud-data}"
BACKUP_DIR="${BACKUP_DIR:-/mnt/backup/nextcloud}"
BORG_REPO="$BACKUP_DIR/borg"
KEEP_DAYS="${KEEP_DAYS:-14}"
RCLONE_REMOTE="${RCLONE_REMOTE:-}"
NC_CONTAINER="${NC_CONTAINER:-nextcloud-aio-nextcloud}"
DB_CONTAINER="${DB_CONTAINER:-nextcloud-aio-database}"
DB_USER="${DB_USER:-oc_nextcloud}"
DB_NAME="${DB_NAME:-nextcloud_database}"
STAMP="$(date +%Y-%m-%d_%H%M)"
export BORG_PASSPHRASE="${BORG_PASSPHRASE:-}"

command -v borg >/dev/null 2>&1 || { echo "Не найден borg: установите BorgBackup (apt install borgbackup)." >&2; exit 1; }
if [ -z "$BORG_PASSPHRASE" ] || [[ "$BORG_PASSPHRASE" == ЗАМЕНИТЕ* ]]; then
  echo "Задайте BORG_PASSPHRASE в .env (длинная случайная фраза)." >&2; exit 1
fi
[ -d "$NEXTCLOUD_DATADIR" ] || { echo "Нет каталога данных: $NEXTCLOUD_DATADIR" >&2; exit 1; }
mkdir -p "$BACKUP_DIR"

TMP="$(mktemp -d)"
maintenance_on=0
cleanup() {
  if [ "$maintenance_on" = 1 ]; then
    docker exec --user www-data "$NC_CONTAINER" php occ maintenance:mode --off || echo "ВНИМАНИЕ: выключите режим обслуживания вручную." >&2
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

if [ ! -d "$BORG_REPO" ]; then
  echo "[$(date -Is)] создаю шифрованный репозиторий Borg (AES-256, repokey-blake2): $BORG_REPO"
  borg init --encryption=repokey-blake2 "$BORG_REPO"
fi

echo "[$(date -Is)] режим обслуживания включён"
docker exec --user www-data "$NC_CONTAINER" php occ maintenance:mode --on
maintenance_on=1

echo "[$(date -Is)] дамп PostgreSQL: $DB_NAME"
docker exec "$DB_CONTAINER" pg_dump --username "$DB_USER" "$DB_NAME" > "$TMP/nextcloud-db.sql"
[ -s "$TMP/nextcloud-db.sql" ] || { echo "Дамп базы пуст: проверьте DB_CONTAINER, DB_USER, DB_NAME." >&2; exit 1; }

echo "[$(date -Is)] borg create: данные и дамп (инкрементально)"
borg create --stats --compression zstd \
  "$BORG_REPO::nextcloud-$STAMP" \
  "$NEXTCLOUD_DATADIR" "$TMP/nextcloud-db.sql"

docker exec --user www-data "$NC_CONTAINER" php occ maintenance:mode --off
maintenance_on=0
echo "[$(date -Is)] режим обслуживания выключен"

echo "[$(date -Is)] ротация: хранится $KEEP_DAYS суточных копий"
borg prune --keep-daily "$KEEP_DAYS" "$BORG_REPO"
borg compact "$BORG_REPO" || true
borg check --repository-only "$BORG_REPO"

if [ -n "$RCLONE_REMOTE" ]; then
  if command -v rclone >/dev/null 2>&1; then
    echo "[$(date -Is)] синхронизация репозитория в облако: $RCLONE_REMOTE"
    rclone sync "$BORG_REPO" "$RCLONE_REMOTE" --transfers 2 --checkers 4
  else
    echo "Внимание: rclone не установлен, облачной копии нет (правило 3-2-1 не выполнено)." >&2
  fi
else
  echo "Внимание: RCLONE_REMOTE не задан, копия вне дома отсутствует (правило 3-2-1 не выполнено)." >&2
fi

echo "[$(date -Is)] готово: $(du -sh "$BORG_REPO" | cut -f1) в репозитории Borg"
