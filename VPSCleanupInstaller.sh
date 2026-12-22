#!/bin/bash
# Главное меню: только при интерактивном запуске без аргументов.
if [[ $# == 0 && -t 0 ]]; then
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'VPSCleanupInstaller' 'Плановое обслуживание VPS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'VPSCleanupInstaller' 'Плановое обслуживание VPS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    printf '%s\n' '  1. Установить / обновить' '  2. Удалить' '  0. Выход'
    read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
    case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
    unset _ui_action
fi
# VPSCleanup — установщик плановой очистки VPS.
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Запустите от имени root.' >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && $1 == --uninstall ) ]] || { echo 'Использование: VPSCleanupInstaller.sh [--uninstall]' >&2; exit 2; }
umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cat > "$work/core.sh" <<'VPS_CLEANUP_CORE'
#!/bin/bash
# Тихий запуск неинтерактивной операции. INSTALL_VERBOSE=1 — полный вывод.
# Рабочая команда остаётся на переднем плане; отдельный процесс только рисует спиннер.
run_with_progress() (
    trap - EXIT ERR
    progress_label=$1; shift
    progress_start=$SECONDS
    progress_log=''
    progress_pid=''
    progress_finish() {
        progress_rc=$?
        trap - EXIT INT TERM HUP
        if [[ -n $progress_pid ]]; then
            kill "$progress_pid" 2>/dev/null || :
            wait "$progress_pid" 2>/dev/null || :
            printf '\r\033[K'
        fi
        if ((progress_rc == 0)); then
            printf '[OK] %s (%s с)\n' "$progress_label" "$((SECONDS-progress_start))"
        else
            printf '[ERROR] %s (код %s)\n' "$progress_label" "$progress_rc" >&2
            [[ -z $progress_log ]] || cat -- "$progress_log" >&2 || :
        fi
        [[ -z $progress_log ]] || rm -f -- "$progress_log" || :
        exit "$progress_rc"
    }
    trap progress_finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ ${INSTALL_VERBOSE:-0} == 1 || ${SNOWY_INSTALL_VERBOSE:-0} == 1 ]] || ! progress_log=$(mktemp "${TMPDIR:-/tmp}/installer-progress.XXXXXXXX"); then
        printf '[INFO] %s...\n' "$progress_label"
        "$@" || exit "$?"
        exit 0
    fi
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        progress_parent=$BASHPID
        (
            trap - EXIT ERR
            trap 'exit 0' INT TERM HUP
            frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
            i=0
            while kill -0 "$progress_parent" 2>/dev/null; do
                elapsed=$((SECONDS-progress_start))
                printf '\r\033[K\033[0;36m%s\033[0m %s [%02d:%02d]' "${frames[i]}" "$progress_label" "$((elapsed/60))" "$((elapsed%60))"
                i=$(((i+1)%${#frames[@]}))
                sleep 0.12
            done
        ) &
        progress_pid=$!
    else
        printf '[INFO] %s...\n' "$progress_label"
    fi
    "$@" > "$progress_log" 2>&1 || exit "$?"
    exit 0
)

# VPSCleanup: плановая очистка без переписывания активных журналов.
set -u -o pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
S=/usr/local/bin/vps-cleanup.sh
DIR=/etc/vps-cleanup
CONF=$DIR/cleanup.conf
LOG=/var/log/vps_cleanup.log
ROT=/etc/logrotate.d/vps-cleanup
BROOT=/var/backups/vps-cleanup
LOCK=/run/vps-cleanup.lock
DRY=0; ERRORS=0; WARNINGS=0; WORK=''; BACKUP=''; TX=0; CRON_CHANGED=0
CHANGED=(); PM=''
log(){
    local level=$1 message=$2 color='' reset=''
    case "${cmd:-}" in
        install|--install|--uninstall)
            case "$level" in SUCCESS) level=OK;; WARNING) level=WARN;; esac
            if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
                case "$level" in INFO) color='\033[1;36m';; OK) color='\033[1;32m';; WARN) color='\033[1;33m';; ERROR) color='\033[1;31m';; esac
                [[ -z $color ]] || reset='\033[0m'
            fi
            printf '%b[%s]%b %s\n' "$color" "$level" "$reset" "$message";;
        *) printf '%s [%s] %s\n' "$(date '+%F %T')" "$level" "$message";;
    esac
}
warn(){ WARNINGS=$((WARNINGS+1)); log WARN "$*"; }
fail(){ ERRORS=$((ERRORS+1)); log ERROR "$*"; }
die(){ log ERROR "$*" >&2; exit 1; }
has(){ command -v "$1" >/dev/null 2>&1; }
# Для конфигурации и исполняемых файлов запрещены ссылки, чужой владелец и запись не от root.
trusted_dir(){ local p=$1 a; while :; do [[ -d $p && ! -L $p ]] || return 1; a=$(stat -c '%u %a' -- "$p") || return 1; [[ ${a%% *} == 0 ]] && (( (8#${a##* } & 0022)==0 )) || return 1; [[ $p != / ]] || break; p=$(dirname -- "$p"); done; }
safe_file(){ local p=$1 a; [[ ! -L $p ]] || return 1; [[ -e $p ]] || return 0; [[ -f $p ]] || return 1; a=$(stat -c '%u %a %h' -- "$p") || return 1; [[ ${a%% *} == 0 && ${a##* } == 1 ]] || return 1; a=${a#* }; (( (8#${a%% *} & 0022)==0 )); }
private_dir(){ [[ ! -L $1 ]] || return 1; [[ -d $1 ]] || mkdir -m 700 -- "$1" || return 1; trusted_dir "$1" && chmod 700 -- "$1"; }
atomic(){ local src=$1 dest=$2 mode=$3 t; trusted_dir "$(dirname -- "$dest")" && safe_file "$dest" || return 1; t=$(mktemp "${dest}.tmp.XXXXXXXX") || return 1; if ! install -m "$mode" -- "$src" "$t" || ! mv -fT -- "$t" "$dest"; then rm -f -- "$t"; return 1; fi; }
# /var/log может иметь root:syslog 775 и быть ссылкой на отдельный диск.
# Проверяем сам журнал, затем открытый дескриптор; не перенаправляем cron в непроверенный путь.
open_log(){ local p parent before after fdinfo a
    parent=$(realpath -e "$(dirname -- "$LOG")") || return 1; trusted_dir "$(dirname -- "$parent")" && [[ -d $parent && $(stat -c %u "$parent") == 0 ]] || return 1
    a=$(stat -c %a "$parent") || return 1; (( (8#$a & 0002)==0 )) || return 1
    p=$parent/${LOG##*/}; safe_file "$p" || return 1
    if [[ ! -e $p ]]; then (set -o noclobber; : > "$p") 2>/dev/null || return 1; fi
    safe_file "$p" || return 1; before=$(stat -c '%d:%i' -- "$p") || return 1
    exec 8>>"$p" || return 1
    fdinfo=/proc/$BASHPID/fd/8; after=$(stat -Lc '%d:%i' "$fdinfo") || return 1
    a=$(stat -Lc '%u %a %h %F' "$fdinfo") || return 1
    [[ $before == "$after" && $a =~ ^0\ ([0-7]+)\ 1\ regular\ (empty\ )?file$ ]] || return 1
    (( (8#${BASH_REMATCH[1]} & 0022)==0 )) || return 1
    safe_file "$p" && [[ $(stat -c '%d:%i' -- "$p") == "$after" ]] || return 1
    exec 1>&8 2>&8
}
num(){ [[ $1 =~ ^(0|[1-9][0-9]{0,5})$ ]] && ((10#$1 <= $2)); }
defaults(){ JOURNALCTL_DEPTH=7; JOURNALCTL_MAXSIZE=0; SECLOG_DEPTH=7; DOCKER_CLEAN=no; DOCKER_VOLUMES=none; KERNEL_CLEAN=no; AUTOREMOVE=no; SCHEDULE='30 3 * * *'; }
valid_schedule(){ local m h d mon dow extra; read -r m h d mon dow extra <<< "$SCHEDULE"; [[ -z $extra && $mon == '*' ]] && num "$m" 59 && num "$h" 23 || return 1; [[ $d == '*' || ( $d =~ ^[1-9][0-9]?$ && $d -le 31 ) ]] || return 1; [[ $dow == '*' || $dow =~ ^[0-6]$ ]] || return 1; [[ $d == '*' || $dow == '*' ]]; }
valid_config(){ num "$JOURNALCTL_DEPTH" 36500 && num "$JOURNALCTL_MAXSIZE" 999999 && num "$SECLOG_DEPTH" 36500 && [[ $DOCKER_CLEAN =~ ^(yes|no)$ && $KERNEL_CLEAN =~ ^(yes|no)$ && $AUTOREMOVE =~ ^(yes|no)$ && $DOCKER_VOLUMES =~ ^(none|anonymous|all)$ ]] && [[ $DOCKER_CLEAN == yes || $DOCKER_VOLUMES == none ]] && valid_schedule; }
read_config(){ local line key value; local -A seen=(); defaults; safe_file "$CONF" && [[ -f $CONF ]] || return 1
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^(JOURNALCTL_DEPTH|JOURNALCTL_MAXSIZE|SECLOG_DEPTH|DOCKER_CLEAN|DOCKER_VOLUMES|KERNEL_CLEAN|AUTOREMOVE|SCHEDULE)=(.*)$ ]] || return 1
        key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}; [[ -z ${seen[$key]+x} ]] || return 1; seen[$key]=1
        printf -v "$key" '%s' "$value"
    done < "$CONF"
    ((${#seen[@]}==8)) && valid_config
}
write_config(){ local k; printf '# Конфигурация VPSCleanup. Не исполняется как Bash.\n'; for k in JOURNALCTL_DEPTH JOURNALCTL_MAXSIZE SECLOG_DEPTH DOCKER_CLEAN DOCKER_VOLUMES KERNEL_CLEAN AUTOREMOVE SCHEDULE; do printf '%s=%s\n' "$k" "${!k}"; done; }
# Безопасная миграция настроек старого скрипта, без source/eval.
legacy_config(){ local k v; [[ -f $S ]] || return 0; safe_file "$S" || return 1
    for k in JOURNALCTL_DEPTH JOURNALCTL_MAXSIZE SECLOG_DEPTH DOCKER_CLEAN KERNEL_CLEAN; do
        v=$(sed -n "s/^$k=\"\([^\"]*\)\"$/\1/p" "$S") || return 1
        [[ -n $v ]] || continue
        case $k in *DEPTH|*MAXSIZE) num "$v" 999999 || return 1;; *) [[ $v =~ ^(yes|no)$ ]] || return 1;; esac
        printf -v "$k" '%s' "$v"
    done
    # Старые volumes и autoremove не включаем автоматически без подтверждения.
    valid_config
}
cron_read(){ local out=$1; if crontab -l > "$out" 2> "$WORK/cron.err"; then return 0; fi; grep -qi 'no crontab' "$WORK/cron.err" || return 1; : > "$out"; }
cron_strip(){ awk -v s="$S" '
    /^[ \t]*#/ {print;next}
    index($0,s) {if($6==s && $1~/^[0-9]+$/ && $2~/^[0-9]+$/ && $3~/^(\*|[0-9]+)$/ && $4=="*" && $5~/^(\*|[0-6])$/ && ((NF==9&&$7==">>"&&$8=="/var/log/vps_cleanup.log"&&$9=="2>&1")||(NF==9&&$7=="--scheduled"&&$8=="#"&&$9=="VPSCleanup")||NF==6))next; print "Неизвестное задание VPSCleanup: "$0 > "/dev/stderr";exit 1}
    {print}' "$1" > "$2"; }
cron_old_schedule(){ local v; v=$(awk -v s="$S" '$6==s {print $1,$2,$3,$4,$5;exit}' "$1"); [[ -n $v ]] || return 0; local old=$SCHEDULE; SCHEDULE=$v; valid_schedule || SCHEDULE=$old; }
ask(){ local v; read -r -p "$1 [$2]: " v || return 1; printf '%s' "${v:-$2}"; }
yesno(){ local a def=n; [[ $2 != yes ]] || def=y; a=$(ask "$1 (y/n)" "$def") || return 1; case $a in y|Y) printf yes;; n|N) printf no;; *) return 1;; esac; }
configure(){ local a d h m dow dom old_m old_h old_d old_mon old_dow old_kind
    read -r old_m old_h old_d old_mon old_dow <<< "$SCHEDULE"
    old_kind=1; [[ $old_dow == '*' ]] || old_kind=2; [[ $old_d == '*' ]] || old_kind=3
    printf '1) Каждый день\n2) Каждую неделю\n3) Каждый месяц\n'
    a=$(ask 'Частота очистки [1-3]' "$old_kind") || die 'Ввод прерван.'; dom='*'; dow='*'
    case $a in 1) :;; 2) d=$old_dow; [[ $d != '*' ]] || d=1; [[ $d != 0 ]] || d=7; a=$(ask 'День недели (1=понедельник, 7=воскресенье)' "$d") || die 'Ввод прерван.'; [[ $a =~ ^[1-7]$ ]] || die 'Неверный день.'; dow=$((a%7));; 3) d=$old_d; [[ $d != '*' ]] || d=1; dom=$(ask 'Число месяца [1-31]' "$d") || die 'Ввод прерван.'; [[ $dom =~ ^([1-9]|[12][0-9]|3[01])$ ]] || die 'Неверное число.'; log INFO 'В месяце без выбранного числа cron пропустит запуск.';; *) die 'Неверная частота.';; esac
    a=$(ask 'Время очистки ЧЧ:ММ' "$(printf '%02d:%02d' "$old_h" "$old_m")") || die 'Ввод прерван.'; [[ $a =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die 'Неверное время.'; h=$((10#${a:0:2})); m=$((10#${a:3:2})); SCHEDULE="$m $h $dom * $dow"
    JOURNALCTL_DEPTH=$(ask 'Дней хранения journald (0 — максимум удаления архивов)' "$JOURNALCTL_DEPTH") || die 'Ввод прерван.'
    JOURNALCTL_MAXSIZE=$(ask 'Максимальный размер архивов journald, МБ (0 — без ограничения)' "$JOURNALCTL_MAXSIZE") || die 'Ввод прерван.'
    SECLOG_DEPTH=$(ask 'Дней хранения архивов security-логов (0 — удалить все архивы)' "$SECLOG_DEPTH") || die 'Ввод прерван.'
    AUTOREMOVE=$(yesno 'Удалять автоматически установленные ненужные пакеты (с проверкой ядер)' "$AUTOREMOVE") || die 'Неверный выбор.'
    KERNEL_CLEAN=$(yesno 'Удалять старые ядра с сохранением резервных' "$KERNEL_CLEAN") || die 'Неверный выбор.'
    DOCKER_CLEAN=$(yesno 'Удалять остановленные контейнеры, неиспользуемые образы, сети и кэш Docker' "$DOCKER_CLEAN") || die 'Неверный выбор.'
    if [[ $DOCKER_CLEAN == yes ]]; then
        log WARN 'После удаления остановленных контейнеров их тома тоже могут стать неиспользуемыми.'
        a=$(ask 'Docker volumes: none — сохранять, anonymous — анонимные, all — все неиспользуемые' "$DOCKER_VOLUMES") || die 'Ввод прерван.'; DOCKER_VOLUMES=$a
        if [[ $a != none ]]; then a=$(ask 'Подтвердите удаление данных томов: введите DELETE' NO) || die 'Ввод прерван.'; [[ $a == DELETE ]] || die 'Удаление томов не подтверждено.'; fi
    else DOCKER_VOLUMES=none; fi
    valid_config || die 'Недопустимая конфигурация.'
    printf '\n'; write_config; printf '\n'; log INFO 'Установка только настраивает расписание. Очистка сейчас не запускается.'
    a=$(yesno 'Сохранить настройки' no) || die 'Ввод прерван.'; [[ $a == yes ]] || die 'Отменено.'
}
choose_pm(){ if has apt-get && has dpkg-query; then PM=apt; elif has dnf && has rpm; then PM=dnf; else return 1; fi; }
# Не прерываем dpkg/RPM посреди транзакции. Ограничиваем ожидание lock и сетевые запросы APT.
apt_cmd(){ apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=1 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 "$@"; }
install_deps(){ local -a p=(); local unit=cron.service newcron=0
    if ! has crontab; then newcron=1; [[ $PM == apt ]] && p+=(cron) || p+=(cronie); fi
    has logrotate || p+=(logrotate); has fuser || p+=(psmisc)
    if ((${#p[@]})); then
        if [[ $PM == apt ]]; then run_with_progress 'Обновление индексов APT' apt_cmd update && DEBIAN_FRONTEND=noninteractive run_with_progress 'Установка зависимостей' apt_cmd install -y --no-install-recommends "${p[@]}" || return 1
        else run_with_progress 'Установка зависимостей' dnf -y install "${p[@]}" || return 1; fi
    fi
    [[ $PM == apt ]] || unit=crond.service
    if ((newcron)); then run_with_progress 'Запуск cron' systemctl enable --now "$unit" || return 1; fi
    has crontab && has logrotate && has fuser && systemctl is-active --quiet "$unit" && systemctl is-enabled --quiet "$unit"
}
backup_one(){ local f=$1 n=${1//\//_}; safe_file "$f" || return 1; [[ ! -e $f ]] || cp -a -- "$f" "$BACKUP/$n"; }
write_one(){ atomic "$@" || return 1; CHANGED+=("$2"); }
rollback(){ local f n; log WARN "Откат локальной конфигурации из $BACKUP"; if ((CRON_CHANGED)); then
    if cron_read "$WORK/cron.rollback" && cmp -s "$WORK/cron.rollback" "$WORK/cron.new"; then crontab "$BACKUP/crontab" || log ERROR 'Не восстановлен crontab'; elif ! cmp -s "$WORK/cron.rollback" "$BACKUP/crontab"; then log ERROR 'Crontab изменён параллельно; копия сохранена.'; fi; fi
    for f in "${CHANGED[@]}"; do n=${f//\//_}; if [[ -f $BACKUP/$n ]]; then atomic "$BACKUP/$n" "$f" "$(stat -c %a "$BACKUP/$n")" || log ERROR "Не восстановлен $f"; else rm -f -- "$f" || log ERROR "Не удалён $f"; fi; done
}
finish(){ local rc=$?; trap - EXIT; if ((rc!=0 && TX)); then rollback; fi; [[ -z $WORK ]] || rm -rf -- "$WORK"; exit "$rc"; }

install_main(){ local self=$1 f
    # Экран установки.
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'VPSCleanupInstaller' 'Плановое обслуживание VPS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'VPSCleanupInstaller' 'Плановое обслуживание VPS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    if [[ ! -e /var/backups && ! -L /var/backups ]]; then trusted_dir /var && mkdir -m 755 /var/backups || die 'Не удалось создать /var/backups.'; fi
    private_dir "$DIR" && private_dir "$BROOT" || die 'Небезопасный каталог конфигурации/резервных копий.'
    for f in "$S" "$CONF"; do trusted_dir "$(dirname "$f")" && safe_file "$f" || die "Небезопасный путь: $f"; done
    if [[ -e $(dirname "$ROT") || -L $(dirname "$ROT") ]]; then
        trusted_dir "$(dirname "$ROT")" && safe_file "$ROT" || die "Небезопасный путь: $ROT"
    fi
    defaults; if [[ -e $CONF ]]; then read_config || die 'Неверная конфигурация.'; else legacy_config || die 'Не удалось прочитать старые настройки.'; fi
    if has crontab; then cron_read "$WORK/cron.old" || die 'Ошибка чтения cron.'; [[ -e $CONF ]] || cron_old_schedule "$WORK/cron.old"; else : > "$WORK/cron.old"; fi
    configure
    BACKUP=$(mktemp -d "$BROOT/install.XXXXXXXX") || die 'Не удалось создать резервную копию.'
    for f in "$S" "$CONF" "$ROT"; do backup_one "$f" || die "Ошибка резервного копирования $f"; done
    cp "$WORK/cron.old" "$BACKUP/crontab" || die 'Не сохранён crontab.'
    install_deps || die 'Зависимости или автозапуск cron не готовы. Проверьте cron/crond.'
    trusted_dir "$(dirname "$ROT")" && safe_file "$ROT" || die "Небезопасный путь: $ROT"
    if [[ -f $BACKUP/${ROT//\//_} ]]; then
        cmp -s "$ROT" "$BACKUP/${ROT//\//_}" || die 'Конфигурация logrotate изменилась параллельно.'
    else
        [[ ! -e $ROT ]] || die 'Конфигурация logrotate появилась во время установки зависимостей.'
    fi
    cron_read "$WORK/cron.check" && cmp -s "$WORK/cron.old" "$WORK/cron.check" || die 'Crontab изменился параллельно.'
    cron_strip "$WORK/cron.old" "$WORK/cron.new" || die 'Неоднозначное задание cron.'
    printf '%s %s --scheduled # VPSCleanup\n' "$SCHEDULE" "$S" >> "$WORK/cron.new"
    write_config > "$WORK/conf" || die 'Не удалось сформировать конфигурацию.'
    cat > "$WORK/logrotate" <<'ROTATE'
/var/log/vps_cleanup.log {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    su root root
    create 0600 root root
}
ROTATE
    bash -n "$self" && logrotate -d -s /dev/null "$WORK/logrotate" > "$WORK/rotate.check" 2>&1 || { cat "$WORK/rotate.check" >&2; die 'Проверка скрипта/ротации не пройдена.'; }
    # Проверяем возможность открыть журнал, не меняя глобальные права /var/log.
    (open_log) || die "Не удалось безопасно открыть $LOG"
    TX=1; write_one "$self" "$S" 700 && write_one "$WORK/conf" "$CONF" 600 && write_one "$WORK/logrotate" "$ROT" 644 || die 'Ошибка записи файлов.'
    CRON_CHANGED=1; run_with_progress 'Установка расписания' crontab "$WORK/cron.new" && cron_read "$WORK/cron.check" && cmp -s "$WORK/cron.new" "$WORK/cron.check" || die 'Не удалось подтвердить cron.'
    TX=0; rm -rf --one-file-system -- "$BACKUP" || die 'Не удалось удалить временную копию.'; log OK "VPSCleanup настроен. Расписание: $SCHEDULE"; log INFO "Проверка: $S --dry-run; журнал: $LOG"
}
# Выполняем команды без подавления ошибок, dry-run не вызывает изменяющие операции.
run(){ local desc=$1; shift; if ((DRY)); then printf '[PLAN] %s: ' "$desc"; printf '%q ' "$@"; printf '\n'; return 0; fi; log INFO "$desc"; if "$@"; then return 0; else local rc=$?; fail "$desc (код $rc)"; return 1; fi; }
limited(){ timeout --signal=TERM --kill-after=15s "$@"; }
# APT: только точные имена пакетов. Защищаем также метапакеты, загрузчики и модули.
protected_pkg(){ local p=${1%%:*}; [[ $p =~ ^(linux-|kernel|kmod|akmod|grub|shim|initramfs|dracut|systemd|libc6|openssh-server|cryptsetup|lvm2|mdadm|zfs|dkms|firmware-|docker|containerd|runc|podman|xray|caddy|nginx|network-manager|ifupdown|iproute2|iptables|nftables|ufw|apt|dpkg) ]]; }
apt_inventory(){ dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\t${Version}\n' > "$WORK/dpkg"; }
apt_plan(){ local p; local -a args=("$@"); apt_cmd -s "${args[@]}" > "$WORK/apt.plan" 2>&1 || { cat "$WORK/apt.plan"; return 1; }
    if grep -Eq '^(Inst|Conf) ' "$WORK/apt.plan"; then return 1; fi
    awk '/^(Remv|Purg) /{print $2}' "$WORK/apt.plan" > "$WORK/apt.remove"
    while IFS= read -r p; do [[ $p =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]] || return 1; done < "$WORK/apt.remove"
}
# Разрешаем только явно перечисленные пакеты, без автоматического удаления зависимостей.
apt_exact(){ local desc=$1 p q found before after; shift; local -a targets=("$@"); ((${#targets[@]})) || return 0
    before=$(sha256sum /var/lib/dpkg/status) || { fail "Не удалось проверить состояние dpkg."; return 1; }
    apt_plan --no-auto-remove purge -- "${targets[@]}" || { fail "Не удалось проверить план: $desc"; return 1; }
    while IFS= read -r p; do found=0; for q in "${targets[@]}"; do if [[ $p == "$q" || ${p%%:*} == "$q" || $p == "${q%%:*}" ]]; then found=1; break; fi; done; if ((!found)); then warn "План затрагивает посторонний пакет $p. Пропускаю: $desc"; return 0; fi; done < "$WORK/apt.remove"
    after=$(sha256sum /var/lib/dpkg/status) || { fail "Не удалось проверить состояние dpkg."; return 1; }
    [[ $before == "$after" ]] || { warn "Состояние dpkg изменилось во время проверки. Пропускаю: $desc"; return 0; }
    cat "$WORK/apt.plan"; run "$desc" apt_cmd -y --no-auto-remove purge -- "${targets[@]}"
}
bootable_apt(){ [[ -s /boot/vmlinuz-$1 && -s /boot/initrd.img-$1 && -d /lib/modules/$1 ]]; }
# Выделяем кандидатов по точным релизам, сохраняем текущее и два последних загрузочных.
select_apt_kernels(){ local current=$1 st p v rel r i=0; local -a boot=(); local -A keep=() releases=();
    while IFS=$'\t' read -r st p v; do [[ $st == ii* ]] || continue; p=${p%%:*}; if [[ $p =~ ^linux-image-(unsigned-)?([0-9][a-zA-Z0-9.+~-]*)$ ]]; then rel=${BASH_REMATCH[2]}; releases[$rel]=1; fi; done < "$WORK/dpkg"
    [[ -n ${releases[$current]+x} ]] && bootable_apt "$current" || return 2
    for r in "${!releases[@]}"; do if bootable_apt "$r"; then printf '%s\n' "$r"; fi; done | sort -Vr > "$WORK/bootable" || return 1
    mapfile -t boot < "$WORK/bootable"; ((${#boot[@]}>=3)) || return 2
    keep[$current]=1; for r in "${boot[@]}"; do keep[$r]=1; i=$((i+1)); ((i<3)) || break; done
    # Сохраняем также самое новое установленное ядро, даже если его загрузка ещё не проверена.
    printf '%s\n' "${!releases[@]}" | sort -Vr > "$WORK/all.kernels" || return 1; read -r r < "$WORK/all.kernels" || return 1; keep[$r]=1
    : > "$WORK/kernel.targets"
    while IFS=$'\t' read -r st p v; do [[ $st == ii* ]] || continue; for r in "${boot[@]}"; do [[ -z ${keep[$r]+x} ]] || continue; case ${p%%:*} in linux-image-"$r"|linux-image-unsigned-"$r"|linux-modules-"$r"|linux-modules-extra-"$r"|linux-headers-"$r") printf '%s\n' "$p" >> "$WORK/kernel.targets";; esac; done; done < "$WORK/dpkg"
    log INFO "Ядра, защищённые от удаления: ${!keep[*]}"
}
clean_apt(){ local p st v rc; local -a pkgs=() eligible=(); apt_inventory || { fail 'Не получен список пакетов APT.'; return; }
    if [[ $KERNEL_CLEAN == yes ]]; then
        if select_apt_kernels "$(uname -r)"; then mapfile -t pkgs < "$WORK/kernel.targets"; apt_exact 'Удаление старых ядер APT' "${pkgs[@]}" || :
        else rc=$?; if [[ $rc == 2 ]]; then warn 'Не подтверждены текущее и резервные загрузочные ядра; очистка ядер пропущена.'; else fail 'Ошибка инвентаризации ядер.'; fi; fi
    fi
    apt_inventory || { fail 'Не удалось обновить список пакетов.'; return; }; pkgs=()
    while IFS=$'\t' read -r st p v; do [[ $st == rc* ]] || continue; protected_pkg "$p" || pkgs+=("$p"); done < "$WORK/dpkg"
    apt_exact 'Очистка остаточных конфигураций APT' "${pkgs[@]}" || :
    if [[ $AUTOREMOVE == yes ]]; then
        if apt_plan autoremove --purge; then
            mapfile -t pkgs < "$WORK/apt.remove"; for p in "${pkgs[@]}"; do if protected_pkg "$p"; then warn "autoremove предлагает защищённый пакет $p; не удаляю его."; else eligible+=("$p"); fi; done
            apt_exact 'Очистка ненужных пакетов APT' "${eligible[@]}" || :
        else fail 'Не удалось проверить autoremove APT.'; fi
    fi
    run 'Очистка устаревшего кэша APT' apt_cmd autoclean -y || :; run 'Очистка кэша APT' apt_cmd clean || :
}
# Разбор англоязычного плана DNF4/DNF5. Неизвестный формат — безопасный пропуск.
dnf_plan_rows(){ awk '
    /^[[:space:]]*(Installing|Upgrading|Downgrading|Reinstalling|Obsoleting|Replacing)([[:space:]][^:]*)?:[[:space:]]*$/ {bad=1;exit 1}
    /^[[:space:]]*Removing([[:space:]][^:]*)?:[[:space:]]*$/ {inremove=1;seen=1;next}
    /^[[:space:]]*Transaction Summary/ {summary=1;inremove=0;next}
    inremove {
        if($0~/^[[:space:]=_-]*$/)next;
        if($1=="Package" && $2=="Arch")next;
        if(NF<3 || $1!~/^[a-zA-Z0-9][a-zA-Z0-9_.+-]*$/ || $2!~/^[a-zA-Z0-9_]+$/ || $3!~/^[a-zA-Z0-9][a-zA-Z0-9:.+_~-]*$/) {bad=1;exit 1}
        print $1,$2,$3; count++
    }
    END{if(bad||!seen||!summary||!count)exit 1}' <<< "$1"
}
dnf_check_plan(){ local text=$1 kind=$2 current=${3:-} p a v rel r i=0; local -A keep=()
    dnf_plan_rows "$text" > "$WORK/dnf.rows" || return 1
    if [[ $kind == kernel ]]; then
        keep[$current]=1; while read -r r; do keep[$r]=1; i=$((i+1)); ((i<3)) || break; done < <(sort -Vr "$WORK/rpm.sorted")
    fi
    while read -r p a v; do
        if [[ $kind == kernel ]]; then
            case $p in kernel|kernel-core|kernel-modules|kernel-modules-core|kernel-modules-extra) :;; *) return 1;; esac
            rel=${v#*:}.$a
            grep -Fxq "$rel" "$WORK/rpm.sorted" && [[ -z ${keep[$rel]+x} ]] || return 1
        else protected_pkg "$p" && return 1; fi
    done < "$WORK/dnf.rows"
    return 0
}
# DNF оставляет running kernel и installonly-пакеты по штатным правилам.
# На нетипичных установках без подтверждённых резервных ядер удаление не выполняем.
clean_dnf(){ local r current output rc i=0 ok=1; local -a releases=() args=();
    if [[ $KERNEL_CLEAN == yes ]]; then
        current=$(uname -r); if rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' > "$WORK/rpm.kernels" 2>/dev/null; then
            sort -Vu "$WORK/rpm.kernels" > "$WORK/rpm.sorted"; mapfile -t releases < "$WORK/rpm.sorted"
            for r in "${releases[@]}"; do if [[ ! -s /boot/vmlinuz-$r || ! -s /boot/initramfs-$r.img || ! -d /lib/modules/$r ]]; then ok=0; fi; done
            if ! grep -Fxq "$current" "$WORK/rpm.sorted" || ((${#releases[@]}<3)); then ok=0; fi
        else ok=0; fi
        if ((ok)); then
            args=(--setopt=installonly_limit=3 --setopt=protect_running_kernel=True --setopt=clean_requirements_on_remove=False remove --oldinstallonly kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra)
            # Предварительный план DNF. --assumeno возвращает 1 при штатном отказе от транзакции.
            output=$(dnf --assumeno "${args[@]}" 2>&1); rc=$?; printf '%s\n' "$output"
            if ((rc==0)); then log INFO 'DNF: нет старых installonly-пакетов к удалению.'
            elif ((rc==1)) && grep -qiE 'operation aborted|transaction aborted|aborted by the user' <<< "$output" && dnf_check_plan "$output" kernel "$current"; then
                # DNF сам защищает запущенное ядро и оставляет три версии. Если набор
                # старых ядер нестандартен, выше операция уже была пропущена.
                run 'Удаление старых ядер DNF' dnf -y "${args[@]}" || :
            else fail 'Не удалось получить подтверждённый план DNF.'; fi
        else warn 'DNF: не подтверждены текущий и резервные загрузочные релизы kernel-core; удаление пропущено.'; fi
    fi
    if [[ $AUTOREMOVE == yes ]]; then
        args=(--exclude='kernel*,kmod*,akmod*,grub*,shim*,dracut*,systemd*,openssh-server*,glibc*,cryptsetup*,lvm2*,mdadm*,zfs*,dkms*,*firmware*' --setopt=protect_running_kernel=True autoremove)
        output=$(dnf --assumeno "${args[@]}" 2>&1); rc=$?; printf '%s\n' "$output"
        if ((rc==0)); then log INFO 'DNF: нет ненужных пакетов.'; elif ((rc==1)) && grep -qiE 'operation aborted|transaction aborted|aborted by the user' <<< "$output" && dnf_check_plan "$output" autoremove; then run 'Очистка ненужных пакетов DNF' dnf -y "${args[@]}" || :; else fail 'Не удалось проверить autoremove DNF.'; fi
    fi
    run 'Очистка кэша DNF' dnf clean all -y || :
}
# Только известные архивы системных журналов верхнего уровня. Не трогаем
# файлы приложений, активные журналы, чужие разделы и открытые архивы.
archive_name(){ [[ $1 =~ ^(syslog|messages|auth\.log|secure|kern\.log|cron(\.log)?|user\.log|ufw\.log|daemon\.log)(\.[1-9][0-9]*|-[0-9]{8}(-[0-9]{6})?)(\.(gz|xz|bz2|zst))?$ ]]; }
clean_logs(){ local parent p name ts now age rc; local -a jargs=(--rotate)
    if has journalctl; then
        if [[ $JOURNALCTL_DEPTH == 0 ]]; then jargs+=(--vacuum-time=1s); else jargs+=("--vacuum-time=${JOURNALCTL_DEPTH}d"); fi
        [[ $JOURNALCTL_MAXSIZE == 0 ]] || jargs+=("--vacuum-size=${JOURNALCTL_MAXSIZE}M")
        run 'Ротация и очистка архивов journald' limited 300 journalctl "${jargs[@]}" || :
    else warn 'journalctl не найден.'; fi
    # Штатная ротация только по существующей политике, без -f. Не меняем чужие конфиги.
    if [[ -f /etc/logrotate.conf ]] && has logrotate; then
        run 'Штатная ротация журналов' limited 300 logrotate /etc/logrotate.conf || :
    else warn 'Штатная конфигурация logrotate не найдена.'; fi
    parent=$(realpath -e "$(dirname -- "$LOG")") || { fail 'Нет каталога /var/log.'; return; }
    [[ -d $parent && $(stat -c %u "$parent") == 0 ]] || { fail 'Не подтверждён владелец каталога журналов.'; return; }
    now=$(date +%s) || { fail 'Не удалось определить время.'; return; }; age=$((SECLOG_DEPTH*86400))
    find "$parent" -xdev -maxdepth 1 -type f -print0 > "$WORK/logs" || { fail 'Не удалось перечислить архивы.'; return; }
    while IFS= read -r -d '' p; do
        name=${p##*/}; archive_name "$name" || continue
        [[ -f $p && ! -L $p && $(stat -c %h -- "$p") == 1 ]] || { warn "Пропущен неоднозначный архив $p"; continue; }
        ts=$(stat -c %Y -- "$p") || { fail "Не удалось прочитать возраст $p"; continue; }
        ((SECLOG_DEPTH==0 || now-ts>=age)) || continue
        if ! has fuser; then warn "Нет fuser, архив $p не удалён."; continue; fi
        if fuser -- "$p" > /dev/null 2> "$WORK/fuser.err"; then warn "Архив занят: $p"; continue; else rc=$?; fi
        if ((rc!=1)) || [[ -s $WORK/fuser.err ]]; then warn "Не удалось проверить открытые дескрипторы $p"; continue; fi
        # Не используем рекурсивное удаление и повторно проверяем вид файла.
        [[ -f $p && ! -L $p && $(stat -c %h -- "$p") == 1 ]] || { warn "Архив изменился: $p"; continue; }
        run "Удаление архивного журнала $name" rm -- "$p" || :
    done < "$WORK/logs"
}
clean_temp(){
    if has systemd-tmpfiles; then
        # Возраст и исключения определяются tmpfiles.d; не удаляем всё содержимое /tmp.
        run 'Очистка временных файлов по системным правилам' limited 300 systemd-tmpfiles --clean --prefix=/tmp --prefix=/var/tmp --prefix=/var/crash --prefix=/var/lib/systemd/coredump || :
    else warn 'systemd-tmpfiles отсутствует; временные файлы и дампы не удалены.'; fi
}
clean_caches(){ local p rev name notes
    if has pip3; then run 'Очистка кэша pip3' limited 300 pip3 cache purge || :
    elif has pip; then run 'Очистка кэша pip' limited 300 pip cache purge || :; fi
    if has npm; then run 'Очистка кэша npm' limited 300 npm cache clean --force || :; fi
    if has snap; then
        if limited 60 snap list --all > "$WORK/snap.list"; then
            awk 'NR>1 && $NF ~ /(^|,)disabled(,|$)/ && $1~/^[a-z0-9][a-z0-9-]*$/ && $3~/^[0-9]+$/ {print $1,$3}' "$WORK/snap.list" > "$WORK/snap.old"
            while read -r name rev; do [[ -n $name && -n $rev ]] || continue; run "Удаление отключённой ревизии Snap $name/$rev" limited 300 snap remove "$name" --revision="$rev" || :; done < "$WORK/snap.old"
        else fail 'Не удалось получить список Snap.'; fi
    fi
}
# Не используем активный удалённый контекст или удалённый DOCKER_HOST.
# Даже после проверки все команды явно привязаны к локальному Unix-сокету.
docker_local(){ local ctx endpoint
    [[ -S /var/run/docker.sock ]] || return 1
    [[ -z ${DOCKER_HOST:-} || ${DOCKER_HOST:-} == unix:///var/run/docker.sock || ${DOCKER_HOST:-} == unix:///run/docker.sock ]] || return 1
    if [[ -n ${DOCKER_CONTEXT:-} && ${DOCKER_CONTEXT:-} != default ]]; then return 1; fi
    if ctx=$(limited 30 docker context show 2>/dev/null); then
        endpoint=$(limited 30 docker context inspect "$ctx" --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || return 1
        [[ $endpoint == unix:///var/run/docker.sock || $endpoint == unix:///run/docker.sock ]] || return 1
    elif [[ -n ${DOCKER_CONTEXT:-} ]] || limited 30 docker context --help >/dev/null 2>&1; then return 1; fi
}
docker_cmd(){ limited 60 env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH docker --host unix:///var/run/docker.sock "$@"; }
docker_limit(){ limited 1800 env -u DOCKER_HOST -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH docker --host unix:///var/run/docker.sock "$@"; }
api_ge_142(){ local a b; [[ $1 =~ ^([0-9]+)\.([0-9]+)$ ]] || return 1; a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; ((10#$a>1 || (10#$a==1 && 10#$b>=42))); }
clean_docker(){ local server client help v driver
    [[ $DOCKER_CLEAN == yes ]] || return 0
    has docker || { warn 'Docker не установлен.'; return 0; }
    docker_local || { fail 'Не подтверждён локальный Docker daemon. Очистка пропущена.'; return; }
    server=$(docker_cmd version --format '{{.Server.APIVersion}}') || { fail 'Docker daemon недоступен.'; return; }
    client=$(docker_cmd version --format '{{.Client.APIVersion}}') || { fail 'Не удалось определить Docker API клиента.'; return; }
    if ((DRY)); then docker_cmd system df || fail 'Не удалось получить оценку использования Docker.'; fi
    run 'Docker: остановленные контейнеры, свободные образы, сети и кэш' docker_limit system prune -a -f || return
    case $DOCKER_VOLUMES in
        none) :;;
        anonymous)
            if api_ge_142 "$server" && api_ge_142 "$client" && [[ -z ${DOCKER_API_VERSION:-} || ${DOCKER_API_VERSION:-} =~ ^[0-9]+\.[0-9]+$ ]] && { [[ -z ${DOCKER_API_VERSION:-} ]] || api_ge_142 "$DOCKER_API_VERSION"; }; then
                run 'Docker: только неиспользуемые анонимные локальные тома' docker_limit volume prune -f || :
            else warn 'Docker API ниже 1.42 или неизвестен: безопасно отделить анонимные тома нельзя, volumes сохранены.'; fi;;
        all)
            # Совместимость со старыми версиями: список неиспользуемых локальных томов,
            # затем обычный rm (без -f). Docker повторно проверяет ссылки контейнеров.
            if ! docker_cmd volume ls -q --filter dangling=true > "$WORK/volumes"; then fail 'Не удалось получить список свободных томов.'; return; fi
            while IFS= read -r v; do
                [[ $v =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { fail 'Недопустимое имя тома.'; continue; }
                driver=$(docker_cmd volume inspect --format '{{.Driver}}' "$v") || { fail "Не удалось проверить том $v"; continue; }
                [[ $driver == local ]] || { warn "Том $v использует сторонний драйвер $driver; пропущен."; continue; }
                run "Docker: удаление неиспользуемого локального тома $v" docker_limit volume rm "$v" || :
            done < "$WORK/volumes";;
    esac
    if ((DRY)) && [[ $DOCKER_VOLUMES != none ]]; then log INFO 'План томов предварительный: после удаления контейнеров могут появиться новые свободные тома.'; fi
}
free_bytes(){ df -B1 --output=avail / | awk 'NR==2 {print $1}'; }
cleanup_main(){ local before after delta
    log INFO "Начало очистки VPS $([[ $DRY == 1 ]] && echo '(предварительный просмотр)' || echo '')"
    before=$(free_bytes) || before=''; [[ $before =~ ^[0-9]+$ ]] || before=''
    if [[ $PM == apt ]]; then clean_apt; else clean_dnf; fi
    clean_caches; clean_logs; clean_temp; clean_docker
    after=$(free_bytes) || after=''; [[ $after =~ ^[0-9]+$ ]] || after=''
    if [[ -n $before && -n $after ]] && ((!DRY)); then delta=$((after-before)); log INFO "Изменение свободного места на /: $delta байт (учитывает также параллельную активность системы)."; fi
    df -h / || fail 'Не удалось получить статистику диска.'
    if ((ERRORS)); then log ERROR "Завершено с ошибками: $ERRORS, предупреждений: $WARNINGS"; return 1; fi
    log INFO "Завершено. Предупреждений: $WARNINGS"; return 0
}
no_mount_tree(){ local p=$1; [[ -r /proc/self/mountinfo ]] && awk -v p="$p" '$5==p || index($5,p "/")==1 {found=1} END{exit found?1:0}' /proc/self/mountinfo; }
uninstall_main(){
    local f answer
    for f in "$DIR" "$BROOT"; do [[ ! -e $f && ! -L $f ]] || { trusted_dir "$f" && no_mount_tree "$f"; } || die "Небезопасный каталог $f"; done
    [[ ! -f $CONF ]] || read_config || die 'Не подтверждена конфигурация VPSCleanup.'
    for f in "$S" "$CONF" "$ROT"; do safe_file "$f" || die "Небезопасный путь: $f"; [[ ! -e $f ]] || trusted_dir "$(dirname "$f")" || die "Небезопасный каталог $f"; done
    [[ ! -f $S ]] || grep -Fxq '# VPSCleanup: плановая очистка без переписывания активных журналов.' "$S" || die 'Не подтверждён установленный скрипт.'
    [[ ! -f $CONF ]] || grep -Fxq '# Конфигурация VPSCleanup. Не исполняется как Bash.' "$CONF" || die 'Не подтверждена принадлежность конфигурации.'
    if [[ -f $ROT ]]; then grep -Fxq '/var/log/vps_cleanup.log {' "$ROT" || die 'Не подтверждена принадлежность logrotate.'; fi
    log INFO 'Удаляются расписание, скрипт, конфигурация и собственная ротация. Собственные журналы и все резервные копии удаляются.'
    read -r -p 'Подтвердите удаление VPSCleanup [y/N]: ' answer || die 'Ввод прерван.'
    [[ $answer == y || $answer == Y ]] || { log INFO 'Удаление отменено.'; return 0; }
    if [[ ! -d /var/backups ]]; then trusted_dir /var && mkdir -m 755 /var/backups || die 'Не удалось создать каталог копий.'; fi
    private_dir "$BROOT" || die 'Небезопасный каталог копий.'
    BACKUP=$(mktemp -d "$BROOT/uninstall.XXXXXXXX") || die 'Не удалось создать копию.'
    for f in "$S" "$CONF" "$ROT"; do backup_one "$f" || die "Не сохранён $f"; done
    cron_read "$BACKUP/crontab" && cron_strip "$BACKUP/crontab" "$WORK/cron.new" || die 'Не удалось проверить cron.'
    cron_read "$WORK/cron.check" && cmp -s "$BACKUP/crontab" "$WORK/cron.check" || die 'Crontab изменился параллельно.'
    TX=1; CRON_CHANGED=1
    crontab "$WORK/cron.new" && cron_read "$WORK/cron.check" && cmp -s "$WORK/cron.new" "$WORK/cron.check" || die 'Не удалось подтвердить cron.'
    for f in "$ROT" "$CONF" "$S"; do CHANGED+=("$f"); rm -f -- "$f" || die "Не удалось удалить $f"; done
    TX=0
    local p
    shopt -s nullglob
    for p in "$LOG" "$LOG".[0-9]*; do
        [[ $p == "$LOG" || $p =~ \.([0-9]+)(\.gz)?$ ]] || continue
        safe_file "$p" && rm -f -- "$p" || die "Не удалён журнал $p; копия: $BACKUP"
    done
    shopt -u nullglob
    trusted_dir "$BROOT" && ! mountpoint -q "$BROOT" && rm -rf --one-file-system -- "$BROOT" || die 'Не удалось очистить резервные копии.'
    rmdir "$DIR" 2>/dev/null || :
    log OK 'VPSCleanup и собственные данные удалены.'
}
main(){ local cmd=${1:-run} f
    [[ $EUID == 0 ]] || die 'Запустите от имени root.'
    choose_pm || die 'Поддерживаются системы apt/dnf.'
    for f in flock timeout stat realpath awk sort find mktemp install; do has "$f" || die "Нет команды $f"; done
    trusted_dir /run && safe_file "$LOCK" || die 'Небезопасный файл блокировки.'
    exec 9>"$LOCK" || die 'Не удалось открыть блокировку.'
    if ! flock -n 9; then log WARN 'Другой экземпляр VPSCleanup выполняется; запуск пропущен.'; [[ $cmd == --scheduled ]] && exit 0 || exit 1; fi
    WORK=$(mktemp -d) || die 'Не удалось создать временный каталог.'
    trap finish EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
    case $cmd in
        --uninstall) [[ $# == 1 ]] || die 'Лишние аргументы.'; uninstall_main;;
        --install) [[ $# == 2 ]] || die 'Не указан файл установщика.'; install_main "$2";;
        --status) trusted_dir "$DIR" && read_config || die 'Некорректная конфигурация.'; write_config; if has crontab; then cron_read "$WORK/cron.status" && grep -F "$S" "$WORK/cron.status" || log WARN 'Задание cron не найдено.'; fi;;
        --dry-run|--scheduled|run) [[ $# -le 1 ]] || die 'Лишние аргументы.'; trusted_dir "$DIR" && read_config || die 'Некорректная конфигурация.'; [[ $cmd != --dry-run ]] || DRY=1; if [[ $cmd == --scheduled ]]; then open_log || die "Не удалось безопасно открыть $LOG"; fi; cleanup_main;;
        *) die 'Использование: vps-cleanup.sh [--dry-run|--status|--scheduled|--uninstall]';;
    esac
}
main "$@"
VPS_CLEANUP_CORE
if [[ ${1:-} == --uninstall ]]; then bash "$work/core.sh" --uninstall; else bash "$work/core.sh" --install "$work/core.sh"; fi
