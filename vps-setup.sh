#!/bin/bash
# ==============================================================================
#  Настройка Ubuntu/Debian-сервера после первичного развёртывания
#  Поддерживаемые ОС:
#    - Ubuntu 22.04 LTS, 24.04 LTS, 26.04 LTS и новее
#    - Debian 12 (Bookworm), 13 (Trixie) и новее
#
#  Флаги запуска:
#    -h, --help   Показать справку и выйти
#    --reset      Сбросить флаги прогресса в /root/.setup/ и начать заново
#
#  Шаги:
#   1.  Проверка прав root
#   2.  Определение ОС (Ubuntu 22.04+ / Debian 12+)
#   3.  Таймзона и синхронизация времени (NTP)
#   4.  Обновление системы
#   5.  [Опционально] Базовый набор утилит
#   6.  Смена пароля root
#   7.  Создание нового пользователя (и установка sudo при необходимости)
#   8.  Проверка ssh-keygen
#   9.  Настройка SSH-ключа (включая импорт из /root/.ssh/authorized_keys)
#   10. Настройка SSH-демона (с проверкой слушающего порта)
#   11. Настройка UFW (IPv4/IPv6 + подсказка текущего IP из SSH-сессии)
#   12. Настройка swap (+ vm.swappiness=10)
#   13. [Опционально] Лимит размера логов journald (200M)
#   14. [Опционально] Включение TCP BBR
#   15. [Опционально] Установка CrowdSec
#   16. Автообновления (unattended-upgrades, авторестарт по выбору)
#   17. [Опционально] sudo без пароля
# ==============================================================================

set -euo pipefail

# Подавляем интерактивные диалоги apt (tzdata, postfix и т.п.)
export DEBIAN_FRONTEND=noninteractive

# ============================================================
#  Цвета и утилиты вывода
# ============================================================
red='\033[0;31m'
green='\033[0;32m'
blue='\033[0;34m'
yellow='\033[0;33m'
cyan='\033[0;36m'
bold='\033[1m'
plain='\033[0m'

TOTAL_STEPS=17
CURRENT_STEP=0
CURRENT_STEP_NAME="инициализация"
SETUP_DIR="/root/.setup"
OS_FAMILY=""
OS_CHECK_MSG=""

log_info()  { echo -e "${blue}   ➜  $*${plain}"; }
log_ok()    { echo -e "${green}   ✓  $*${plain}"; }
log_warn()  { echo -e "${yellow}   ⚠  $*${plain}"; }
log_error() { echo -e "${red}   ✗  $*${plain}"; }
log_step()  { echo -e "${cyan}   •  $*${plain}"; }

# section: заголовок шага.
# Намеренно без рамок с фиксированной шириной — printf %-Ns считает ширину
# в байтах, а не символах, и кириллица (2 байта/символ) ломает выравнивание.
section() {
    CURRENT_STEP=$(( CURRENT_STEP + 1 ))
    CURRENT_STEP_NAME="$*"
    echo
    echo -e "${bold}${blue}═══ Шаг $CURRENT_STEP/$TOTAL_STEPS ═══ $* ═══════════════════════${plain}"
}

show_help() {
    cat << 'EOF'
VPS First Setup — интерактивная первоначальная настройка нового VPS.

Поддерживаемые ОС:
  - Ubuntu 22.04 LTS и новее
  - Debian 12 (Bookworm) и новее

Использование:
  sudo bash vps-setup.sh [опции]

Опции:
  -h, --help   Показать эту справку и выйти
  --reset      Удалить сохранённый прогресс (/root/.setup/) и начать с шага 1

Быстрый запуск:
  bash <(curl -Ls https://raw.githubusercontent.com/vldslvshvchk/vps-first-setup/main/vps-setup.sh)
EOF
}

# die: завершение с ошибкой, контекстной подсказкой и инструкцией для повтора
die() {
    local message="$1"
    local hint="${2:-}"
    echo
    echo -e "${red}${bold}══════════════════════════════════════════════════════${plain}"
    log_error "ОШИБКА на шаге $CURRENT_STEP: $CURRENT_STEP_NAME"
    log_error "$message"
    if [[ -n "$hint" ]]; then
        echo
        echo -e "${yellow}${bold}  Что делать перед повторным запуском:${plain}"
        echo -e "${yellow}$hint${plain}"
    fi
    echo
    # $0 указывает на реальный файл только если скрипт запущен как
    # "bash script.sh". Если он выполняется через пайп или process substitution,
    # $0 — это /proc/.../fd/... или /dev/fd/..., а не сохраняемый файл.
    if [[ -f "$0" ]]; then
        echo -e "${yellow}  Повторный запуск: sudo bash $(realpath "$0")${plain}"
    else
        echo -e "${yellow}  Скрипт был запущен через пайп — сохраните его в файл и запустите:${plain}"
        echo -e "${yellow}    sudo bash vps-setup.sh${plain}"
    fi
    echo -e "${red}${bold}══════════════════════════════════════════════════════${plain}"
    echo
    exit 1
}

# ============================================================
#  Состояние и флаги завершённых шагов
# ============================================================
# Каждый шаг (кроме 1 и 2) после успешного выполнения создаёт флаг в
# /root/.setup/step_<id>_done. При повторном запуске шаги с флагом пропускаются.
# Флаги удаляются только в самом конце — после полного успешного завершения.
step_done() {
    [ -f "$SETUP_DIR/step_${1}_done" ]
}

mark_done() {
    touch "$SETUP_DIR/step_${1}_done"
    log_ok "Шаг отмечен как выполненный ($1)"
}

save_state() {
    local key="$1"
    local value="$2"
    printf '%s\n' "$value" > "$SETUP_DIR/$key"
}

load_state() {
    local key="$1"
    local default="${2:-}"
    if [[ -f "$SETUP_DIR/$key" ]]; then
        cat "$SETUP_DIR/$key"
    else
        printf '%s' "$default"
    fi
}

# ============================================================
#  Управление временными файлами
# ============================================================
# Единый глобальный trap — множественные trap EXIT перезаписывают друг друга.
_TMPFILES=()
cleanup_tmpfiles() {
    local f
    [ "${#_TMPFILES[@]}" -eq 0 ] && return 0
    for f in "${_TMPFILES[@]}"; do
        rm -f "$f"
    done
}

# tmpfile_remove: немедленно удаляет файл и убирает из очереди cleanup.
# Удаляем по точному совпадению индекса (не подстроки).
tmpfile_remove() {
    local target="$1"
    rm -f "$target"
    local i
    for i in "${!_TMPFILES[@]}"; do
        if [[ "${_TMPFILES[$i]}" == "$target" ]]; then
            unset '_TMPFILES[i]'
        fi
    done
    return 0
}

# ============================================================
#  Вспомогательные функции (также используются в автотестах)
# ============================================================

# trim: убирает пробелы и табуляции по краям строки.
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ver_ge: возвращает 0 если $1 >= $2 (сравнение версий).
ver_ge() {
    [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

# is_supported_os: проверяет поддержку ОС по полям из /etc/os-release.
# Устанавливает OS_FAMILY (ubuntu|debian) и OS_CHECK_MSG.
is_supported_os() {
    local os_id="$1"
    local os_name="$2"
    local os_version="$3"
    OS_FAMILY=""
    OS_CHECK_MSG=""

    if [[ "${os_id,,}" == "ubuntu" || "$os_name" == *"Ubuntu"* ]]; then
        if [[ -z "$os_version" ]]; then
            OS_CHECK_MSG="Не удалось определить версию Ubuntu (VERSION_ID пуст в /etc/os-release)"
            return 1
        elif ver_ge "$os_version" "22.04"; then
            OS_FAMILY="ubuntu"
            OS_CHECK_MSG="Ubuntu $os_version — поддерживается"
            return 0
        else
            OS_CHECK_MSG="Ubuntu $os_version не поддерживается (минимум 22.04 LTS)"
            return 1
        fi
    elif [[ "${os_id,,}" == "debian" || "$os_name" == *"Debian"* ]]; then
        if [[ -z "$os_version" ]]; then
            OS_CHECK_MSG="Не удалось определить версию Debian (VERSION_ID пуст в /etc/os-release)"
            return 1
        elif ver_ge "$os_version" "12"; then
            OS_FAMILY="debian"
            OS_CHECK_MSG="Debian $os_version — поддерживается"
            return 0
        else
            OS_CHECK_MSG="Debian $os_version не поддерживается (минимум Debian 12 Bookworm)"
            return 1
        fi
    else
        OS_CHECK_MSG="ОС не поддерживается: ${os_name:-неизвестна} ${os_version:-}"
        return 1
    fi
}

# validate_ipv4_addr: проверяет чистый IPv4-адрес без маски.
validate_ipv4_addr() {
    local ip="$1"
    [[ ! "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && return 1

    local IFS='.'
    local octets
    read -ra octets <<< "$ip"
    local octet
    for octet in "${octets[@]}"; do
        # Отклоняем ведущие нули ("010" трактуется неоднозначно)
        if [[ "$octet" =~ ^0[0-9]+$ ]]; then
            return 1
        fi
        (( 10#$octet > 255 )) && return 1
    done
    return 0
}

# validate_ipv6_addr: проверяет чистый IPv6-адрес без маски (pure bash).
validate_ipv6_addr() {
    local addr="$1"
    [[ -z "$addr" || "$addr" != *":"* ]] && return 1
    # Запрещаем ':::' и более одного '::'
    [[ "$addr" == *":::"* ]] && return 1
    local stripped="${addr//::/}"
    local double_count=$(( ( ${#addr} - ${#stripped} ) / 2 ))
    (( double_count > 1 )) && return 1

    # Одиночное ':' в начале или конце недопустимо
    if [[ "$addr" == :* && "$addr" != ::* ]]; then return 1; fi
    if [[ "$addr" == *: && "$addr" != *:: ]]; then return 1; fi

    local has_double=false
    (( double_count == 1 )) && has_double=true

    local ipv4_groups=0
    local work="$addr"
    # Поддержка IPv4-mapped IPv6 (например ::ffff:192.0.2.1)
    if [[ "$work" == *"."* ]]; then
        local tail="${work##*:}"
        validate_ipv4_addr "$tail" || return 1
        ipv4_groups=2
        local prefix="${work%:*}"
        # Если строка вида "::192.0.2.1", сохраняем "::"
        if [[ "$prefix" == *: ]]; then
            work="${prefix}:"
        elif [[ -z "$prefix" ]]; then
            return 1
        else
            work="$prefix"
        fi
    fi

    local groups_count=0
    local rest="$work"
    local part
    # Разбираем вручную, чтобы корректно обрабатывать пустые сегменты от '::'
    while true; do
        if [[ "$rest" == *":"* ]]; then
            part="${rest%%:*}"
            rest="${rest#*:}"
            if [[ -n "$part" ]]; then
                [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                groups_count=$(( groups_count + 1 ))
            fi
        else
            if [[ -n "$rest" ]]; then
                [[ "$rest" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                groups_count=$(( groups_count + 1 ))
            fi
            break
        fi
    done

    local total_groups=$(( groups_count + ipv4_groups ))
    if [[ "$has_double" == true ]]; then
        (( total_groups < 8 )) || return 1
    else
        (( total_groups == 8 )) || return 1
    fi
    return 0
}

# validate_ip: проверяет IPv4 или IPv6 (с опциональной CIDR-маской).
validate_ip() {
    local input="$1"
    [[ -z "$input" || "$input" == "/" ]] && return 1

    # Не более одного символа '/'
    local no_slash="${input//\//}"
    local slash_count=$(( ${#input} - ${#no_slash} ))
    (( slash_count > 1 )) && return 1

    local addr="${input%%/*}"
    local has_mask=false
    local mask=""
    if (( slash_count == 1 )); then
        has_mask=true
        mask="${input#*/}"
        [[ ! "$mask" =~ ^[0-9]+$ ]] && return 1
    fi

    if [[ "$addr" == *":"* ]]; then
        validate_ipv6_addr "$addr" || return 1
        if [[ "$has_mask" == true ]]; then
            [[ "$mask" =~ ^0[0-9]+$ ]] && return 1
            (( 10#$mask <= 128 )) || return 1
        fi
        return 0
    else
        validate_ipv4_addr "$addr" || return 1
        if [[ "$has_mask" == true ]]; then
            [[ "$mask" =~ ^0[0-9]+$ ]] && return 1
            (( 10#$mask <= 32 )) || return 1
        fi
        return 0
    fi
}

# parse_ssh_client_ip: извлекает IP клиента из переменной окружения SSH_CLIENT.
parse_ssh_client_ip() {
    local raw="${1:-${SSH_CLIENT:-}}"
    raw=$(trim "$raw")
    [[ -z "$raw" ]] && return 1
    local ip="${raw%% *}"
    ip=$(trim "$ip")
    if validate_ip "$ip" && [[ "$ip" != *"/"* ]]; then
        printf '%s' "$ip"
        return 0
    fi
    return 1
}

# apply_sshd_config: выводит обновлённый sshd_config в stdout.
# Если в конфиге есть блок Match, недостающие глобальные директивы вставляются
# ДО него — Port внутри Match запрещён и ломает sshd -t.
apply_sshd_config() {
    local config_file="$1"
    local new_port="$2"
    local max_sessions="${3:-4}"
    awk -v new_port="$new_port" -v max_sessions="$max_sessions" '
    BEGIN { port_set=0; password_auth_set=0; kbd_set=0; inserted=0 }
    !inserted && /^[[:space:]]*Match[[:space:]]+/ {
        if (!port_set)          { print "Port", new_port; port_set=1 }
        if (!password_auth_set) { print "PasswordAuthentication no"; password_auth_set=1 }
        if (!kbd_set)           { print "KbdInteractiveAuthentication no"; kbd_set=1 }
        inserted=1
    }
    /^[[:space:]]*#?[[:space:]]*Port[[:space:]]+/ {
        if (!port_set) { print "Port", new_port; port_set=1; next }
    }
    /^[[:space:]]*#?[[:space:]]*PermitRootLogin[[:space:]]+/              { print "PermitRootLogin no";              next }
    /^[[:space:]]*#?[[:space:]]*MaxAuthTries[[:space:]]+/                 { print "MaxAuthTries 3";                  next }
    /^[[:space:]]*#?[[:space:]]*MaxSessions[[:space:]]+/                  { print "MaxSessions", max_sessions;       next }
    /^[[:space:]]*#?[[:space:]]*PubkeyAuthentication[[:space:]]+/         { print "PubkeyAuthentication yes";        next }
    /^[[:space:]]*#?[[:space:]]*PasswordAuthentication[[:space:]]+/ {
        if (!password_auth_set) { print "PasswordAuthentication no"; password_auth_set=1; next }
    }
    /^[[:space:]]*#?[[:space:]]*KbdInteractiveAuthentication[[:space:]]+/ {
        if (!kbd_set) { print "KbdInteractiveAuthentication no"; kbd_set=1; next }
    }
    /^[[:space:]]*#?[[:space:]]*X11Forwarding[[:space:]]+/                { print "X11Forwarding no";                next }
    { print }
    END {
        if (!port_set)          print "Port", new_port
        if (!password_auth_set) print "PasswordAuthentication no"
        if (!kbd_set)           print "KbdInteractiveAuthentication no"
    }
    ' "$config_file"
}

# apply_sshd_dropin: обновляет переопределяющие директивы в sshd_config.d/*.conf.
apply_sshd_dropin() {
    local config_file="$1"
    local new_port="$2"
    awk -v new_port="$new_port" '
    /^[[:space:]]*PasswordAuthentication[[:space:]]+/       { print "PasswordAuthentication no";       next }
    /^[[:space:]]*KbdInteractiveAuthentication[[:space:]]+/ { print "KbdInteractiveAuthentication no"; next }
    /^[[:space:]]*PermitRootLogin[[:space:]]+/              { print "PermitRootLogin no";              next }
    /^[[:space:]]*PubkeyAuthentication[[:space:]]+/         { print "PubkeyAuthentication yes";        next }
    /^[[:space:]]*Port[[:space:]]+/                         { print "Port", new_port;                  next }
    { print }
    ' "$config_file"
}

# set_unattended_param: обновляет директиву в 50unattended-upgrades через awk.
# Меняет только первое реальное определение (активное или закомментированное "//"),
# не затрагивая обычные комментарии с упоминанием параметра; если строки нет — дописывает.
set_unattended_param() {
    local key="$1"
    local value="$2"
    local file="$3"
    local tmp
    tmp=$(mktemp)
    _TMPFILES+=("$tmp")
    if ! { awk -v key="$key" -v val="$value" '
        BEGIN { done = 0 }
        !done && $0 ~ "^[[:space:]]*(//[[:space:]]*)?" key "[[:space:]]+\"" {
            print key " \"" val "\";"
            done = 1
            next
        }
        { print }
        END {
            if (!done) print key " \"" val "\";"
        }
    ' "$file" > "$tmp" && cp "$tmp" "$file"; }; then
        tmpfile_remove "$tmp"
        return 1
    fi
    tmpfile_remove "$tmp"
    return 0
}

# ask_yn: возвращает 0 при y/yes, 1 при n/no.
# Читаем строку целиком (read -r), чтобы лишние символы не попадали
# в следующий запрос ввода, и повторяем при пустом/некорректном ответе.
ask_yn() {
    local prompt="$1"
    local reply=''
    while true; do
        echo -ne "${yellow}  ?  $prompt (y/n): ${plain}"
        if ! read -r reply; then
            echo
            die "Неожиданный конец ввода (EOF) при ожидании ответа на: $prompt"
        fi
        reply=$(trim "$reply")
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     log_error "Введите y или n" ;;
        esac
    done
}

# set_password: устанавливает пароль с повтором при ошибке.
set_password() {
    local target_user="$1"
    log_info "Установка пароля для пользователя: ${bold}$target_user${plain}"
    while true; do
        if passwd "$target_user"; then
            log_ok "Пароль пользователя $target_user установлен"
            break
        elif [[ ! -t 0 ]]; then
            die "Не удалось установить пароль для $target_user (неинтерактивный ввод)"
        else
            log_error "Не удалось установить пароль — попробуем ещё раз"
        fi
    done
}

# pkg_installed: проверяет установлен ли пакет через dpkg-query.
pkg_installed() {
    LC_ALL=C dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

# user_in_group: проверяет членство пользователя в группе.
user_in_group() {
    id -nG "$1" | tr ' ' '\n' | grep -qxF -- "$2"
}

# verify_port_listening: проверяет, слушает ли кто-то указанный TCP-порт.
verify_port_listening() {
    local port="$1"
    if ! command -v ss &>/dev/null; then
        return 2
    fi
    ss -tlnH "( sport = :$port )" 2>/dev/null | grep -q .
}

# restart_ssh: применяет новый sshd_config и перезапускает SSH.
# На Ubuntu 24.04+ (и некоторых образах Debian) SSH может работать через
# socket activation (ssh.socket), где Port из sshd_config игнорируется.
restart_ssh() {
    if systemctl is-enabled ssh.socket &>/dev/null || systemctl is-active --quiet ssh.socket; then
        log_info "Обнаружена socket activation (ssh.socket)"
        log_info "Порт из sshd_config игнорируется в этом режиме — переключаемся на ssh.service"
        if systemctl is-enabled ssh.socket &>/dev/null; then
            systemctl disable --now ssh.socket || die \
                "Не удалось отключить ssh.socket" \
                "  systemctl status ssh.socket
  systemctl disable --now ssh.socket"
        else
            systemctl stop ssh.socket || die \
                "Не удалось остановить ssh.socket" \
                "  systemctl status ssh.socket
  systemctl stop ssh.socket"
        fi
        systemctl daemon-reload
        log_ok "ssh.socket отключён — Port из sshd_config теперь применяется"
    fi

    log_info "Перезапуск SSH-сервиса..."
    systemctl enable ssh.service 2>/dev/null || systemctl enable sshd.service 2>/dev/null || true

    if ! systemctl restart ssh.service 2>/dev/null; then
        systemctl restart sshd.service || die \
            "Не удалось перезапустить SSH-сервис" \
            "  journalctl -u ssh --no-pager -n 30
  systemctl status ssh"
    fi
    log_ok "SSH-сервис перезапущен и включён в автозагрузку"
}

# check_internet: проверяет доступность интернета перед сетевыми операциями.
check_internet() {
    log_info "Проверка подключения к интернету..."
    local ok=false
    if command -v curl &>/dev/null && curl -sS -o /dev/null --max-time 5 https://1.1.1.1 &>/dev/null; then
        ok=true
    elif command -v ping &>/dev/null && ping -c 1 -W 3 8.8.8.8 &>/dev/null; then
        ok=true
    fi
    if [[ "$ok" != true ]]; then
        die \
            "Нет подключения к интернету" \
            "  Проверьте сетевые настройки сервера:
  ip a
  ip route
  ping 8.8.8.8
  cat /etc/resolv.conf"
    fi
    log_ok "Интернет доступен"
}

# apt_wait: ждёт освобождения dpkg/apt локов перед запуском переданной команды.
apt_wait() {
    local LOCK_FILES=(
        /var/lib/dpkg/lock-frontend
        /var/lib/dpkg/lock
        /var/lib/apt/lists/lock
        /var/cache/apt/archives/lock
    )
    local MAX_WAIT=120
    local WAITED=0
    local INTERVAL=3
    local busy=true
    local lock_tool=""

    if command -v fuser &>/dev/null; then
        lock_tool="fuser"
    elif command -v lsof &>/dev/null; then
        lock_tool="lsof"
    else
        log_warn "Утилиты fuser/lsof не найдены — пропускаем ожидание dpkg/apt локов"
        busy=false
    fi

    while $busy; do
        busy=false
        local lock
        for lock in "${LOCK_FILES[@]}"; do
            if [ -f "$lock" ] && "$lock_tool" "$lock" &>/dev/null; then
                busy=true
                break
            fi
        done

        if $busy; then
            if (( WAITED == 0 )); then
                log_warn "apt заблокирован другим процессом — ждём освобождения (до ${MAX_WAIT}с)..."
            fi
            if (( WAITED >= MAX_WAIT )); then
                die \
                    "apt не освободился за ${MAX_WAIT} секунд" \
                    "  Найдите процесс, держащий лок:
  fuser /var/lib/dpkg/lock-frontend
  fuser /var/lib/dpkg/lock
  Или остановите фоновые обновления:
  systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service"
            fi
            sleep "$INTERVAL"
            WAITED=$(( WAITED + INTERVAL ))
        fi
    done

    if (( WAITED > 0 )); then
        log_ok "apt освободился (ждали ${WAITED}с)"
    fi

    "$@"
}

# ============================================================
#  Основной сценарий
# ============================================================
main() {
    local reset_state=false
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            --reset)
                reset_state=true
                shift
                ;;
            *)
                log_error "Неизвестный аргумент: $1"
                echo "  Запустите с --help для просмотра доступных опций."
                exit 1
                ;;
        esac
    done

    trap cleanup_tmpfiles EXIT

    # ============================================================
    #  1. Проверка прав root
    # ============================================================
    section "Проверка прав root"

    if [[ $EUID -ne 0 ]]; then
        echo -e "${red}${bold}"
        echo "  Скрипт должен быть запущен с правами root."
        echo "  Выполните: sudo -i"
        echo "  Затем запустите скрипт повторно."
        echo -e "${plain}"
        exit 1
    fi
    log_ok "Запущен от root"

    if [[ "$reset_state" == true ]]; then
        rm -rf "$SETUP_DIR"
        log_warn "Флаги прогресса в $SETUP_DIR сброшены — начинаем заново"
    fi

    # ============================================================
    #  2. Определение ОС
    # ============================================================
    section "Определение ОС"

    [ -f /etc/os-release ] || die \
        "Файл /etc/os-release не найден — невозможно определить ОС" \
        "  Поддерживается Ubuntu 22.04 LTS+ и Debian 12+"

    # shellcheck source=/dev/null
    . /etc/os-release
    local OS_ID="${ID:-}"
    local OS_NAME="${NAME:-}"
    local OS_VERSION="${VERSION_ID:-}"
    log_step "Обнаружена ОС: ${bold}$OS_NAME $OS_VERSION${plain}"

    if is_supported_os "$OS_ID" "$OS_NAME" "$OS_VERSION"; then
        log_ok "$OS_CHECK_MSG (семейство: $OS_FAMILY)"
    else
        die "$OS_CHECK_MSG" \
            "  Поддерживаются: Ubuntu 22.04 LTS+ и Debian 12 (Bookworm)+"
    fi

    # Создаём каталог флагов только после подтверждения root и поддерживаемой ОС
    mkdir -p "$SETUP_DIR"
    chmod 700 "$SETUP_DIR"

    # ============================================================
    #  3. Таймзона и синхронизация времени
    # ============================================================
    section "Таймзона и синхронизация времени"

    if step_done timezone; then
        log_ok "Шаг уже выполнен — пропускаем"
    else
        local TIMEZONE
        TIMEZONE=$(timedatectl show -p Timezone --value 2>/dev/null || echo "неизвестна")
        log_step "Текущая таймзона: ${bold}$TIMEZONE${plain}"

        if ask_yn "Хотите изменить таймзону?"; then
            echo
            echo -e "${cyan}   Популярные таймзоны:${plain}"
            echo -e "${cyan}   1) Europe/Moscow       — Москва (UTC+3)${plain}"
            echo -e "${cyan}   2) Europe/Kaliningrad  — Калининград (UTC+2)${plain}"
            echo -e "${cyan}   3) Asia/Yekaterinburg  — Екатеринбург (UTC+5)${plain}"
            echo -e "${cyan}   4) Asia/Novosibirsk    — Новосибирск (UTC+7)${plain}"
            echo -e "${cyan}   5) Asia/Krasnoyarsk    — Красноярск (UTC+7)${plain}"
            echo -e "${cyan}   6) Asia/Irkutsk        — Иркутск (UTC+8)${plain}"
            echo -e "${cyan}   7) Asia/Yakutsk        — Якутск (UTC+9)${plain}"
            echo -e "${cyan}   8) Asia/Vladivostok    — Владивосток (UTC+10)${plain}"
            echo -e "${cyan}   9) Europe/London       — Лондон (UTC+0/+1)${plain}"
            echo -e "${cyan}  10) Europe/Berlin       — Берлин (UTC+1/+2)${plain}"
            echo -e "${cyan}  11) America/New_York    — Нью-Йорк (UTC-5/-4)${plain}"
            echo -e "${cyan}  12) America/Los_Angeles — Лос-Анджелес (UTC-8/-7)${plain}"
            echo -e "${cyan}  13) UTC                 — UTC (без смещения)${plain}"
            echo -e "${cyan}   0) Ввести вручную${plain}"
            echo

            local -A TZ_MAP=(
                [1]="Europe/Moscow"
                [2]="Europe/Kaliningrad"
                [3]="Asia/Yekaterinburg"
                [4]="Asia/Novosibirsk"
                [5]="Asia/Krasnoyarsk"
                [6]="Asia/Irkutsk"
                [7]="Asia/Yakutsk"
                [8]="Asia/Vladivostok"
                [9]="Europe/London"
                [10]="Europe/Berlin"
                [11]="America/New_York"
                [12]="America/Los_Angeles"
                [13]="UTC"
            )

            local chosen_tz=''
            local tz_choice=''
            while true; do
                read -r -p "  Введите номер или 0 для ручного ввода: " tz_choice
                tz_choice=$(trim "$tz_choice")
                if [[ "$tz_choice" == "0" ]]; then
                    log_info "Полный список: timedatectl list-timezones"
                    log_info "Поиск по названию: timedatectl list-timezones | grep -i <название>"
                    while true; do
                        read -r -p "  Введите таймзону (Region/City): " chosen_tz
                        chosen_tz=$(trim "$chosen_tz")
                        if timedatectl list-timezones | grep -xF -- "$chosen_tz" >/dev/null; then
                            break
                        else
                            log_error "Неизвестная таймзона: '$chosen_tz' — попробуйте снова"
                        fi
                    done
                    break
                elif [[ "$tz_choice" =~ ^[0-9]+$ ]] && [[ -n "${TZ_MAP[$tz_choice]:-}" ]]; then
                    chosen_tz="${TZ_MAP[$tz_choice]}"
                    break
                else
                    log_error "Введите число от 0 до 13"
                fi
            done

            timedatectl set-timezone "$chosen_tz"
            log_ok "Таймзона установлена: $chosen_tz"
        else
            log_ok "Таймзона оставлена: $TIMEZONE"
        fi

        # Проверяем и включаем NTP (на минимальных образах демон может отсутствовать)
        local ntp_state
        ntp_state=$(timedatectl show -p NTP --value 2>/dev/null || echo "unknown")
        if [[ "$ntp_state" == "yes" ]]; then
            log_ok "Синхронизация времени (NTP) уже включена"
        elif timedatectl set-ntp true &>/dev/null; then
            log_ok "Синхронизация времени (NTP) включена"
        else
            log_warn "Не удалось включить NTP автоматически (возможно, не установлен systemd-timesyncd/chrony)"
        fi

        mark_done timezone
    fi

    # ============================================================
    #  4. Обновление системы
    # ============================================================
    section "Обновление системы"

    if step_done upgrade; then
        log_ok "Шаг уже выполнен — пропускаем"
    else
        check_internet
        log_info "Обновление списка пакетов..."
        apt_wait apt-get update -q || die \
            "Ошибка при apt-get update" \
            "  1. Проверьте интернет: ping 8.8.8.8
  2. Проверьте sources.list: cat /etc/apt/sources.list
  3. Исправьте повреждённые пакеты: dpkg --configure -a"

        log_info "Установка обновлений (это может занять несколько минут)..."
        apt_wait apt-get upgrade -y -q \
            -o Dpkg::Options::="--force-confdef" \
            -o Dpkg::Options::="--force-confold" \
            || die \
            "Ошибка при apt-get upgrade" \
            "  1. Исправьте повреждённые зависимости: apt-get install -f
  2. Исправьте незавершённые установки: dpkg --configure -a
  3. Повторите обновление вручную: apt-get upgrade -y"

        mark_done upgrade
        log_ok "Система успешно обновлена"

        log_warn "Рекомендуется перезагрузка (особенно если обновлялось ядро)"
        if ask_yn "Перезагрузить сервер сейчас?"; then
            log_ok "Перезагрузка..."
            log_warn "После перезагрузки запустите скрипт повторно — он продолжит с шага 5"
            reboot
            exit 0
        else
            log_warn "Перезагрузка отложена — рекомендуется перезагрузить вручную до продолжения"
        fi
    fi

    # ============================================================
    #  5. Базовый набор утилит (опционально)
    # ============================================================
    section "Базовый набор утилит (опционально)"

    local BASE_UTILS_INSTALLED=false
    if step_done base_utils; then
        log_ok "Шаг уже выполнен — пропускаем"
        [[ "$(load_state base_utils_mode false)" == "true" ]] && BASE_UTILS_INSTALLED=true
    else
        local -a BASE_PKGS=(curl wget git htop tmux ncdu jq unzip ca-certificates gnupg iproute2 iputils-ping psmisc)
        log_info "Пакеты: ${BASE_PKGS[*]}"
        if ask_yn "Установить базовый набор утилит?"; then
            check_internet
            apt_wait apt-get install -y -q "${BASE_PKGS[@]}" || die \
                "Ошибка при установке базовых утилит" \
                "  apt-get install -f && apt-get install -y ${BASE_PKGS[*]}"
            log_ok "Базовые утилиты установлены"
            BASE_UTILS_INSTALLED=true
        else
            log_ok "Установка базовых утилит пропущена"
        fi
        save_state base_utils_mode "$BASE_UTILS_INSTALLED"
        mark_done base_utils
    fi

    # ============================================================
    #  6. Смена пароля root
    # ============================================================
    section "Смена пароля root"
    # Сам пароль нигде не сохраняется — отмечается только факт прохождения шага.
    if step_done root_passwd; then
        log_ok "Шаг уже выполнен — пропускаем"
    else
        set_password root
        mark_done root_passwd
    fi

    # ============================================================
    #  7. Создание нового пользователя
    # ============================================================
    section "Создание нового пользователя"

    local username=''
    if step_done create_user; then
        log_ok "Шаг уже выполнен — пропускаем"
        username=$(load_state username "")
        if [[ -z "$username" ]]; then
            die \
                "Шаг помечен как выполненный, но файл с именем пользователя не найден" \
                "  Удалите флаг и повторите: rm -f $SETUP_DIR/step_create_user_done $SETUP_DIR/username"
        fi
        log_step "Пользователь из предыдущего запуска: ${bold}$username${plain}"
    else
        # На минимальном Debian пакет sudo не предустановлен (и группы sudo нет).
        if ! pkg_installed sudo || ! command -v sudo &>/dev/null; then
            log_info "Пакет sudo не найден — устанавливаем..."
            check_internet
            apt_wait apt-get install -y -q sudo || die \
                "Не удалось установить пакет sudo" \
                "  apt-get install -y sudo"
            log_ok "Пакет sudo установлен"
        fi

        while true; do
            read -r -p "  Имя пользователя: " username
            username=$(trim "$username")
            if [[ "$username" == "root" ]]; then
                log_error "Нельзя указывать root — создайте отдельного пользователя"
            elif [[ "$username" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
                break
            else
                log_error "Недопустимое имя. Строчные буквы, цифры, '-' или '_', до 32 символов"
            fi
        done

        local USER_IS_NEW=false
        if id "$username" &>/dev/null; then
            log_warn "Пользователь ${bold}$username${plain} уже существует — пропускаем создание"
        else
            useradd -m -s /bin/bash "$username" || die \
                "Не удалось создать пользователя $username" \
                "  Проверьте: getent passwd $username
  Если запись повреждена: userdel -r $username"
            log_ok "Пользователь $username создан"
            USER_IS_NEW=true
        fi

        if [[ "$USER_IS_NEW" == true ]]; then
            set_password "$username"
        fi

        if user_in_group "$username" sudo; then
            log_ok "$username уже в группе sudo"
        else
            usermod -aG sudo "$username" || die \
                "Не удалось добавить $username в группу sudo" \
                "  Выполните вручную: usermod -aG sudo $username"
            log_ok "$username добавлен в группу sudo"
        fi

        save_state username "$username"
        mark_done create_user
    fi

    # ============================================================
    #  8. Проверка ssh-keygen
    # ============================================================
    section "Проверка ssh-keygen"

    if step_done ssh_keygen; then
        log_ok "Шаг уже выполнен — пропускаем"
    else
        if ! command -v ssh-keygen &>/dev/null; then
            log_warn "ssh-keygen не найден — устанавливаем openssh-client..."
            apt_wait apt-get install -y -q openssh-client || die \
                "Не удалось установить openssh-client" \
                "  apt-get install -y openssh-client"
            log_ok "openssh-client установлен"
        else
            log_ok "ssh-keygen доступен: $(command -v ssh-keygen)"
        fi
        mark_done ssh_keygen
    fi

    # ============================================================
    #  9. Настройка SSH-ключа
    # ============================================================
    section "Настройка SSH-ключа"

    local USER_HOME
    USER_HOME=$(getent passwd "$username" | cut -d: -f6 || true)
    if [[ -z "$USER_HOME" ]]; then
        die \
            "Не удалось определить домашний каталог пользователя $username" \
            "  Проверьте: getent passwd $username"
    fi
    local SSH_DIR="$USER_HOME/.ssh"
    local AUTH_KEYS="$SSH_DIR/authorized_keys"
    local ROOT_AUTH_KEYS="/root/.ssh/authorized_keys"

    if step_done ssh_key; then
        log_ok "Шаг уже выполнен — пропускаем"
        log_step "Текущее содержимое authorized_keys:"
        ssh-keygen -l -f "$AUTH_KEYS" 2>/dev/null | while read -r line; do
            log_step "$line"
        done || log_warn "  (не удалось прочитать ключи)"
    else
        mkdir -p "$SSH_DIR"
        chmod 700 "$SSH_DIR"
        touch "$AUTH_KEYS"
        chmod 600 "$AUTH_KEYS"
        chown -R "$username":"$username" "$SSH_DIR"

        # Временный файл для валидации ключей (удалится при выходе из скрипта)
        local SSH_KEY_TMP
        SSH_KEY_TMP=$(mktemp /tmp/sshkey_validate.XXXXXX)
        _TMPFILES+=("$SSH_KEY_TMP")

        validate_ssh_key() {
            local key="$1"
            [[ -z "$key" ]] && return 1
            printf '%s\n' "$key" > "$SSH_KEY_TMP"
            ssh-keygen -l -f "$SSH_KEY_TMP" &>/dev/null
        }

        append_unique_key() {
            local key="$1"
            if grep -qxF -- "$key" "$AUTH_KEYS" 2>/dev/null; then
                return 1
            fi
            if [[ -s "$AUTH_KEYS" && -n "$(tail -c1 "$AUTH_KEYS")" ]]; then
                printf '\n' >> "$AUTH_KEYS"
            fi
            printf '%s\n' "$key" >> "$AUTH_KEYS"
            return 0
        }

        # Показываем уже добавленные ключи пользователя
        if [[ -s "$AUTH_KEYS" ]]; then
            local EXISTING_KEYS
            EXISTING_KEYS=$(ssh-keygen -l -f "$AUTH_KEYS" 2>/dev/null | wc -l) || EXISTING_KEYS=0
            if (( EXISTING_KEYS > 0 )); then
                log_warn "В authorized_keys уже есть ключей: $EXISTING_KEYS"
                ssh-keygen -l -f "$AUTH_KEYS" 2>/dev/null | while read -r line; do
                    log_step "$line"
                done
            fi
        fi

        # Предлагаем импортировать существующие ключи из /root/.ssh/authorized_keys
        local keys_imported=0
        if [[ -s "$ROOT_AUTH_KEYS" ]] && ssh-keygen -l -f "$ROOT_AUTH_KEYS" &>/dev/null; then
            log_info "Обнаружены SSH-ключи в $ROOT_AUTH_KEYS:"
            ssh-keygen -l -f "$ROOT_AUTH_KEYS" 2>/dev/null | while read -r line; do
                log_step "$line"
            done
            if ask_yn "Скопировать эти ключи пользователю $username?"; then
                local root_line
                while IFS= read -r root_line || [[ -n "$root_line" ]]; do
                    root_line=$(trim "$root_line")
                    [[ -z "$root_line" || "$root_line" == \#* ]] && continue
                    if validate_ssh_key "$root_line"; then
                        if append_unique_key "$root_line"; then
                            keys_imported=$(( keys_imported + 1 ))
                        fi
                    fi
                done < "$ROOT_AUTH_KEYS"
                log_ok "Импортировано новых ключей из root: $keys_imported"
            fi
        fi

        # Если уже есть ключи (в т.ч. импортированные), спрашиваем нужно ли добавить ещё
        local need_manual_key=true
        local current_count
        current_count=$(ssh-keygen -l -f "$AUTH_KEYS" 2>/dev/null | wc -l) || current_count=0
        if (( current_count > 0 )); then
            if ! ask_yn "Добавить ещё один SSH-ключ вручную?"; then
                need_manual_key=false
            fi
        fi

        if [[ "$need_manual_key" == true ]]; then
            log_info "Поддерживаемые форматы ключей:"
            log_step "RSA:     ssh-rsa AAAAB3NzaC1yc2E..."
            log_step "ED25519: ssh-ed25519 AAAAC3NzaC1lZDI1N...  (рекомендуется)"
            log_step "ECDSA:   ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTI..."

            local ssh_key=''
            while true; do
                read -r -p "  Введите SSH-ключ: " ssh_key
                ssh_key=$(trim "$ssh_key")
                if validate_ssh_key "$ssh_key"; then
                    if append_unique_key "$ssh_key"; then
                        log_ok "SSH-ключ добавлен"
                    else
                        log_warn "Этот ключ уже есть в authorized_keys — пропускаем"
                    fi
                    break
                else
                    log_error "Ключ не прошёл проверку ssh-keygen — скопируйте его полностью, без переносов строк"
                fi
            done
        fi

        chown "$username":"$username" "$AUTH_KEYS"
        chmod 600 "$AUTH_KEYS"
        tmpfile_remove "$SSH_KEY_TMP"

        if ssh-keygen -l -f "$AUTH_KEYS" &>/dev/null; then
            local KEY_COUNT
            KEY_COUNT=$(ssh-keygen -l -f "$AUTH_KEYS" 2>/dev/null | wc -l) || KEY_COUNT=0
            log_ok "authorized_keys валиден, ключей: $KEY_COUNT"
        else
            log_warn "Не удалось прочитать authorized_keys — проверьте вручную: cat $AUTH_KEYS"
        fi

        mark_done ssh_key
    fi

    # ============================================================
    #  10. Настройка SSH-демона
    # ============================================================
    section "Настройка SSH-демона"

    local MAIN_CONFIG="/etc/ssh/sshd_config"
    local CONFIG_DIR="/etc/ssh/sshd_config.d"
    local NEW_PORT=""
    local MAIN_CONFIG_BACKUP=""

    if step_done sshd; then
        log_ok "Шаг уже выполнен — пропускаем"
        NEW_PORT=$(load_state ssh_port "")
        MAIN_CONFIG_BACKUP=$(load_state sshd_backup_path "")
        if [[ -z "$NEW_PORT" ]]; then
            die \
                "Шаг помечен как выполненный, но файл с портом не найден" \
                "  Удалите флаг и повторите: rm -f $SETUP_DIR/step_sshd_done $SETUP_DIR/ssh_port"
        fi
        log_step "SSH-порт из предыдущего запуска: ${bold}$NEW_PORT${plain}"
    else
        if ! command -v sshd &>/dev/null || [[ ! -f "$MAIN_CONFIG" ]]; then
            die \
                "openssh-server не установлен или $MAIN_CONFIG не найден" \
                "  apt-get install -y openssh-server"
        fi

        MAIN_CONFIG_BACKUP="${MAIN_CONFIG}.backup.$(date +%Y%m%d_%H%M%S)"
        local CURRENT_SSH_PORT="неизвестен"
        local SS_PORT
        SS_PORT=$(ss -tlnpH 2>/dev/null \
            | awk '/sshd|ssh/ && !/127\.|::1/ {print $4; exit}' \
            | sed -E 's/.*:([0-9]+)$/\1/' || true)
        if [[ -n "$SS_PORT" && "$SS_PORT" =~ ^[0-9]+$ ]]; then
            CURRENT_SSH_PORT="$SS_PORT"
        elif systemctl is-active --quiet ssh.socket 2>/dev/null; then
            local SOCK_PORT
            SOCK_PORT=$(systemctl show ssh.socket -p Listen --value 2>/dev/null \
                | tr ' ' '\n' | sed -nE 's/.*:([0-9]+)$/\1/p; s/^([0-9]+)$/\1/p' | head -n1 || true)
            [[ -n "$SOCK_PORT" && "$SOCK_PORT" =~ ^[0-9]+$ ]] && CURRENT_SSH_PORT="$SOCK_PORT"
        fi
        if [[ "$CURRENT_SSH_PORT" == "неизвестен" && -f "$MAIN_CONFIG" ]]; then
            local CFG_PORT
            CFG_PORT=$(grep -E "^[[:space:]]*Port[[:space:]]+" "$MAIN_CONFIG" 2>/dev/null \
                | awk '{print $2; exit}' || true)
            [[ -n "$CFG_PORT" && "$CFG_PORT" =~ ^[0-9]+$ ]] && CURRENT_SSH_PORT="$CFG_PORT"
        fi
        log_step "Текущий SSH-порт: ${bold}$CURRENT_SSH_PORT${plain}"
        log_step "Посмотреть статистику портов: https://www.shodan.io/search/facet?query=ssh&facet=port"

        while true; do
            read -r -p "  Введите новый порт SSH (1024–65535): " NEW_PORT
            NEW_PORT=$(trim "$NEW_PORT")
            if [[ "$NEW_PORT" =~ ^[0-9]+$ ]] \
                && (( 10#$NEW_PORT >= 1024 && 10#$NEW_PORT <= 65535 )); then
                NEW_PORT=$(( 10#$NEW_PORT ))

                if [[ "$NEW_PORT" == "$CURRENT_SSH_PORT" ]]; then
                    log_info "Порт $NEW_PORT совпадает с текущим SSH-портом — оставляем"
                    break
                fi
                if verify_port_listening "$NEW_PORT"; then
                    local OCCUPANT
                    OCCUPANT=$(ss -tlnH "( sport = :$NEW_PORT )" 2>/dev/null | awk '{print $NF}')
                    log_error "Порт $NEW_PORT занят: $OCCUPANT — выберите другой"
                else
                    log_info "Буду использовать порт $NEW_PORT"
                    break
                fi
            else
                log_error "Неверный порт — введите число от 1024 до 65535"
            fi
        done

        local MAX_SESSIONS=4
        local sessions_input=''
        read -r -p "  Лимит MaxSessions (1–20, Enter = 4, удобно для VS Code/SFTP): " sessions_input
        sessions_input=$(trim "$sessions_input")
        if [[ -z "$sessions_input" ]]; then
            MAX_SESSIONS=4
        elif [[ "$sessions_input" =~ ^[0-9]+$ ]] && (( 10#$sessions_input >= 1 && 10#$sessions_input <= 20 )); then
            MAX_SESSIONS=$(( 10#$sessions_input ))
        else
            log_warn "Некорректное значение '$sessions_input' — используем значение по умолчанию: 4"
            MAX_SESSIONS=4
        fi
        log_step "MaxSessions: ${bold}$MAX_SESSIONS${plain}"

        cp "$MAIN_CONFIG" "$MAIN_CONFIG_BACKUP"
        log_ok "Бэкап сохранён: $MAIN_CONFIG_BACKUP"

        local TMP_FILE
        TMP_FILE=$(mktemp)
        _TMPFILES+=("$TMP_FILE")

        if ! { apply_sshd_config "$MAIN_CONFIG" "$NEW_PORT" "$MAX_SESSIONS" > "$TMP_FILE" && cp "$TMP_FILE" "$MAIN_CONFIG"; }; then
            die \
                "Ошибка при обновлении $MAIN_CONFIG" \
                "  Оригинал сохранён в: $MAIN_CONFIG_BACKUP
  Восстановить: cp $MAIN_CONFIG_BACKUP $MAIN_CONFIG"
        fi
        tmpfile_remove "$TMP_FILE"

        # Обработка drop-in файлов в sshd_config.d/ (first-match-wins).
        local -a CONFIG_DIR_ORIGS=()
        local -a CONFIG_DIR_BAKS=()
        if [ -d "$CONFIG_DIR" ]; then
            log_info "Проверка дополнительных конфигов в $CONFIG_DIR..."
            local config_file
            for config_file in "$CONFIG_DIR"/*.conf; do
                [ -f "$config_file" ] || continue
                if grep -Eq "^[[:space:]]*(PasswordAuthentication|KbdInteractiveAuthentication|PermitRootLogin|PubkeyAuthentication|Port)[[:space:]]+" "$config_file"; then
                    local local_bak dropin_tmp
                    local_bak=$(mktemp)
                    _TMPFILES+=("$local_bak")
                    cp "$config_file" "$local_bak"
                    CONFIG_DIR_ORIGS+=("$config_file")
                    CONFIG_DIR_BAKS+=("$local_bak")

                    log_info "  → Обновляем переопределённые директивы в $(basename "$config_file")"
                    dropin_tmp=$(mktemp)
                    _TMPFILES+=("$dropin_tmp")
                    apply_sshd_dropin "$config_file" "$NEW_PORT" > "$dropin_tmp" && cp "$dropin_tmp" "$config_file"
                    tmpfile_remove "$dropin_tmp"
                fi
            done
        fi

        log_info "Проверка конфигурации sshd..."
        if ! sshd -t 2>&1; then
            log_error "Конфигурация SSH содержит ошибки — восстанавливаем бэкапы..."
            cp "$MAIN_CONFIG_BACKUP" "$MAIN_CONFIG"
            local idx
            for idx in "${!CONFIG_DIR_ORIGS[@]}"; do
                cp "${CONFIG_DIR_BAKS[$idx]}" "${CONFIG_DIR_ORIGS[$idx]}"
            done
            die \
                "sshd -t обнаружил ошибки. Конфиги восстановлены из бэкапа." \
                "  Бэкап: $MAIN_CONFIG_BACKUP
  Текущие конфиги восстановлены автоматически.
  Проверьте вручную: sshd -t
  Логи: journalctl -u ssh --no-pager -n 20"
        fi
        local bak_path
        for bak_path in "${CONFIG_DIR_BAKS[@]}"; do
            tmpfile_remove "$bak_path"
        done
        log_ok "Конфигурация SSH корректна"

        echo
        log_warn "════════════════════════════════════════════════════════"
        log_warn "  ВАЖНО: сейчас изменится SSH-порт и режим работы службы."
        log_warn "  НЕ закрывайте текущую сессию!"
        log_warn "  После перезапуска откройте НОВОЕ окно и проверьте:"
        log_warn "    ssh $username@<IP-сервера> -p $NEW_PORT"
        log_warn "  Закрывайте текущую сессию только после успешного входа."
        log_warn "════════════════════════════════════════════════════════"
        echo

        restart_ssh

        # Проверяем, что порт реально слушается после перезапуска
        local port_ok=false
        for _ in 1 2 3; do
            if verify_port_listening "$NEW_PORT"; then
                port_ok=true
                break
            fi
            sleep 1
        done

        if [[ "$port_ok" == true ]]; then
            log_ok "Подтверждено: SSH слушает порт ${bold}$NEW_PORT${plain}"
        elif ! command -v ss &>/dev/null; then
            log_warn "Утилита ss не найдена — проверьте порт вручную: netstat -tlnp | grep $NEW_PORT"
        else
            log_error "Не удалось подтвердить прослушивание порта $NEW_PORT!"
            log_warn "НЕ закрывайте текущую сессию и проверьте:"
            log_warn "  systemctl status ssh"
            log_warn "  journalctl -u ssh --no-pager -n 30"
            die "SSH не начал слушать порт $NEW_PORT" \
                "  Оригинальный конфиг: $MAIN_CONFIG_BACKUP
  Проверьте: ss -tlnp && sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication)'"
        fi

        save_state ssh_port "$NEW_PORT"
        save_state sshd_backup_path "$MAIN_CONFIG_BACKUP"
        mark_done sshd
    fi

    # ============================================================
    #  11. Настройка UFW
    # ============================================================
    section "Настройка UFW"

    local UFW_SSH_MODE="any"
    if step_done ufw; then
        log_ok "Шаг уже выполнен — пропускаем"
        UFW_SSH_MODE=$(load_state ufw_mode "any")
        log_step "UFW SSH-режим из предыдущего запуска: ${bold}$UFW_SSH_MODE${plain}"
    else
        echo
        log_warn "Перед включением файрвола убедитесь, что вы можете войти"
        log_warn "в НОВОМ окне терминала по команде:"
        log_warn "  ssh $username@<IP-сервера> -p $NEW_PORT"
        if ! ask_yn "Вы проверили вход в новом окне (или хотите продолжить настройку UFW)?"; then
            log_warn "Настройка UFW отложена. Прогресс сохранён — после проверки запустите скрипт снова."
            exit 0
        fi

        if ! pkg_installed ufw; then
            check_internet
            apt_wait apt-get install -y -q ufw || die \
                "Не удалось установить ufw" \
                "  apt-get install -y ufw"
            log_ok "UFW установлен"
        else
            log_ok "UFW уже установлен"
        fi

        if ! LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active"; then
            ufw --force reset
            log_info "Правила UFW сброшены (UFW не был активен)"
        fi

        ufw default deny incoming
        ufw default allow outgoing
        log_ok "Политика: входящие запрещены, исходящие разрешены"

        local detected_ip=""
        detected_ip=$(parse_ssh_client_ip || true)
        if [[ -n "$detected_ip" ]]; then
            log_step "Ваш текущий IP по SSH-сессии: ${bold}$detected_ip${plain}"
        fi

        log_warn "Статический (белый) IP повысит безопасность — SSH будет доступен только с него"
        if ask_yn "Ограничить SSH только с вашего IP (поддерживаются IPv4 и IPv6)?"; then
            local WHITE_IP=''
            while true; do
                if [[ -n "$detected_ip" ]]; then
                    read -r -p "  Ваш IP или CIDR (Enter = $detected_ip): " WHITE_IP
                    WHITE_IP=$(trim "$WHITE_IP")
                    [[ -z "$WHITE_IP" ]] && WHITE_IP="$detected_ip"
                else
                    read -r -p "  Ваш IP или CIDR (например, 1.2.3.4, 1.2.3.0/24 или 2001:db8::/32): " WHITE_IP
                    WHITE_IP=$(trim "$WHITE_IP")
                fi

                if validate_ip "$WHITE_IP"; then
                    if [[ "$WHITE_IP" == *":"* ]] && grep -Eq "^[[:space:]]*IPV6=no" /etc/default/ufw 2>/dev/null; then
                        log_warn "В /etc/default/ufw указано IPV6=no — правило IPv6 может не примениться"
                    fi
                    ufw allow from "$WHITE_IP" to any port "$NEW_PORT" proto tcp || die \
                        "Ошибка при добавлении правила UFW" \
                        "  ufw allow from $WHITE_IP to any port $NEW_PORT proto tcp"
                    log_ok "SSH разрешён только с $WHITE_IP → порт $NEW_PORT/tcp"
                    UFW_SSH_MODE="$WHITE_IP"
                    break
                else
                    log_error "Неверный IP — введите корректный IPv4/IPv6 или CIDR"
                fi
            done
        else
            ufw allow "$NEW_PORT"/tcp || die \
                "Ошибка при добавлении правила UFW для SSH" \
                "  ufw allow $NEW_PORT/tcp"
            log_ok "SSH разрешён с любого IP → порт $NEW_PORT/tcp"
        fi

        log_warn "Включаем файрвол — держите текущую сессию открытой на случай ошибки"
        ufw --force enable || die \
            "Не удалось включить UFW" \
            "  ufw --force reset
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow $NEW_PORT/tcp
  ufw --force enable"
        log_ok "UFW включён"

        save_state ufw_mode "$UFW_SSH_MODE"
        mark_done ufw
    fi

    # ============================================================
    #  12. Настройка swap (+ vm.swappiness=10)
    # ============================================================
    section "Настройка swap"

    local SWAP_ACTIVE=false
    if step_done swap; then
        log_ok "Шаг уже выполнен — пропускаем"
        if (( $(swapon --show --noheadings 2>/dev/null | wc -l) > 0 )); then
            SWAP_ACTIVE=true
        fi
    else
        local SWAP_TOTAL
        SWAP_TOTAL=$(swapon --show --noheadings 2>/dev/null | wc -l)

        if (( SWAP_TOTAL > 0 )); then
            log_ok "Swap уже настроен:"
            swapon --show | while read -r line; do log_step "$line"; done
            SWAP_ACTIVE=true
        else
            log_warn "Swap не обнаружен"
            if ask_yn "Создать swap-файл?"; then
                local SWAP_SIZE=''
                local size_check=''
                while true; do
                    read -r -p "  Размер swap (например, 1G, 2G, 512M): " SWAP_SIZE
                    SWAP_SIZE=$(trim "$SWAP_SIZE")
                    if [[ "$SWAP_SIZE" =~ ^[0-9]+[MGmg]$ ]]; then
                        size_check="${SWAP_SIZE%[MGmg]}"
                        if (( 10#$size_check == 0 )); then
                            log_error "Размер не может быть нулевым — введите положительное число"
                            continue
                        fi
                        break
                    else
                        log_error "Неверный формат — примеры: 512M, 1G, 2G"
                    fi
                done

                local SWAPFILE="/swapfile"
                if [ -f "$SWAPFILE" ]; then
                    log_warn "Найден существующий $SWAPFILE — удаляем (незавершённый предыдущий запуск)"
                    swapoff "$SWAPFILE" 2>/dev/null || true
                    rm -f "$SWAPFILE"
                fi

                local swap_num="${SWAP_SIZE%[MGmg]}"
                local swap_unit="${SWAP_SIZE: -1}"
                local swap_mb=$(( 10#$swap_num ))
                if [[ "${swap_unit,,}" == "g" ]]; then
                    swap_mb=$(( 10#$swap_num * 1024 ))
                fi

                if fallocate -l "${swap_mb}M" "$SWAPFILE" 2>/dev/null; then
                    log_ok "Swap-файл создан через fallocate"
                else
                    log_warn "fallocate не поддерживается ФС — используем dd (медленнее)..."
                    dd if=/dev/zero of="$SWAPFILE" bs=1M count="$swap_mb" status=progress \
                        || die \
                            "Ошибка при создании swap-файла" \
                            "  Проверьте свободное место: df -h
  Удалите незавершённый файл: rm -f $SWAPFILE"
                fi

                chmod 600 "$SWAPFILE"
                mkswap "$SWAPFILE" || die "Ошибка при форматировании swap" "  mkswap $SWAPFILE"
                swapon "$SWAPFILE" || die "Ошибка при подключении swap"   "  swapon $SWAPFILE"

                if ! grep -qE "^[[:space:]]*${SWAPFILE}[[:space:]]" /etc/fstab; then
                    echo "$SWAPFILE none swap defaults 0 0" >> /etc/fstab
                    log_ok "Запись добавлена в /etc/fstab — swap подключится автоматически после перезагрузки"
                else
                    log_ok "Запись о swap уже есть в /etc/fstab"
                fi

                # Снижаем swappiness, чтобы ядро предпочитало ОЗУ
                mkdir -p /etc/sysctl.d
                echo "vm.swappiness = 10" > /etc/sysctl.d/99-swappiness.conf
                if sysctl -p /etc/sysctl.d/99-swappiness.conf &>/dev/null; then
                    log_ok "Установлен vm.swappiness = 10 (/etc/sysctl.d/99-swappiness.conf)"
                else
                    log_warn "Не удалось применить vm.swappiness = 10 (ограничение контейнера)"
                fi

                log_ok "Swap $SWAP_SIZE активирован:"
                swapon --show | while read -r line; do log_step "$line"; done
                SWAP_ACTIVE=true
            else
                log_warn "Создание swap пропущено"
            fi
        fi

        mark_done swap
    fi

    # ============================================================
    #  13. Лимит размера логов journald (опционально)
    # ============================================================
    section "Лимит размера логов journald (опционально)"

    local JOURNALD_CONF="/etc/systemd/journald.conf.d/99-size.conf"
    local JOURNALD_LIMITED=false
    if step_done journald; then
        log_ok "Шаг уже выполнен — пропускаем"
        [[ -f "$JOURNALD_CONF" ]] && JOURNALD_LIMITED=true
    else
        if [[ -f "$JOURNALD_CONF" ]]; then
            log_ok "Лимит journald уже настроен: $JOURNALD_CONF"
            JOURNALD_LIMITED=true
        elif ask_yn "Ограничить размер логов systemd-journald (SystemMaxUse=200M)?"; then
            mkdir -p /etc/systemd/journald.conf.d
            cat > "$JOURNALD_CONF" << 'EOF'
[Journal]
SystemMaxUse=200M
EOF
            if systemctl restart systemd-journald &>/dev/null; then
                log_ok "Лимит journald применён: SystemMaxUse=200M ($JOURNALD_CONF)"
            else
                log_warn "Конфиг записан ($JOURNALD_CONF), но перезапуск systemd-journald не удался"
            fi
            JOURNALD_LIMITED=true
        else
            log_ok "Настройка лимита journald пропущена"
        fi
        mark_done journald
    fi

    # ============================================================
    #  14. Включение TCP BBR (опционально)
    # ============================================================
    section "Оптимизация сети: TCP BBR (опционально)"

    local BBR_CONF="/etc/sysctl.d/99-bbr.conf"
    local BBR_ACTIVE=false
    if step_done bbr; then
        log_ok "Шаг уже выполнен — пропускаем"
        if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" == "bbr" ]]; then
            BBR_ACTIVE=true
        fi
    else
        local current_cc
        current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "неизвестен")
        log_step "Текущий алгоритм управления перегрузкой TCP: ${bold}$current_cc${plain}"

        if [[ "$current_cc" == "bbr" ]]; then
            log_ok "TCP BBR уже включён"
            BBR_ACTIVE=true
        elif ask_yn "Включить TCP BBR (рекомендуется для VPN/прокси и высокой задержки)?"; then
            modprobe tcp_bbr 2>/dev/null || true
            if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
                mkdir -p /etc/sysctl.d
                cat > "$BBR_CONF" << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
                if sysctl -p "$BBR_CONF" &>/dev/null \
                    && [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" == "bbr" ]]; then
                    log_ok "TCP BBR включён ($BBR_CONF)"
                    BBR_ACTIVE=true
                else
                    rm -f "$BBR_CONF"
                    log_warn "Не удалось активировать TCP BBR (возможно, ограничение контейнера/ядра)"
                fi
            else
                log_warn "Текущее ядро не поддерживает TCP BBR — шаг пропущен"
            fi
        else
            log_ok "Включение TCP BBR пропущено"
        fi
        mark_done bbr
    fi

    # ============================================================
    #  15. Установка CrowdSec (опционально)
    # ============================================================
    section "Установка CrowdSec"

    local CROWDSEC_ACTIVE=false
    if step_done crowdsec; then
        log_ok "Шаг уже выполнен — пропускаем"
        command -v cscli &>/dev/null && CROWDSEC_ACTIVE=true
    else
        log_info "CrowdSec — система обнаружения и блокировки атак (бан-агент + firewall-боунсер)"
        local INSTALL_CROWDSEC=false
        if command -v cscli &>/dev/null; then
            log_ok "CrowdSec уже установлен — пропускаем установку"
            INSTALL_CROWDSEC=true
        elif ask_yn "Установить CrowdSec?"; then
            INSTALL_CROWDSEC=true
        else
            log_warn "Установка CrowdSec пропущена"
        fi

        if [[ "$INSTALL_CROWDSEC" == true ]]; then
            if ! command -v cscli &>/dev/null; then
                check_internet

                if ! command -v curl &>/dev/null; then
                    log_info "curl не найден — устанавливаем..."
                    apt_wait apt-get install -y -q curl || die \
                        "Не удалось установить curl" \
                        "  apt-get install -y curl"
                fi

                local CROWDSEC_INSTALLER
                CROWDSEC_INSTALLER=$(mktemp)
                _TMPFILES+=("$CROWDSEC_INSTALLER")

                log_info "Загрузка официального установщика CrowdSec..."
                curl -fsSL https://install.crowdsec.net -o "$CROWDSEC_INSTALLER" || die \
                    "Не удалось загрузить установщик CrowdSec" \
                    "  Проверьте интернет: ping 8.8.8.8
  Документация: https://docs.crowdsec.net/docs/getting_started/install_crowdsec/"

                log_info "Запуск установщика (добавляет репозиторий CrowdSec)..."
                apt_wait sh "$CROWDSEC_INSTALLER" || die \
                    "Ошибка установщика CrowdSec" \
                    "  Попробуйте добавить репозиторий вручную:
  curl -s https://packagecloud.io/install/repositories/crowdsec/crowdsec/script.deb.sh | bash
  Документация: https://docs.crowdsec.net/docs/getting_started/install_crowdsec/"
                tmpfile_remove "$CROWDSEC_INSTALLER"

                log_info "Установка пакета crowdsec..."
                apt_wait apt-get update -q || die "Ошибка apt-get update" "  apt-get update"
                apt_wait apt-get install -y -q crowdsec || die \
                    "Ошибка при установке crowdsec" \
                    "  apt-get install -f
  dpkg --configure -a
  apt-get install -y crowdsec"
                log_ok "CrowdSec установлен"
            fi

            systemctl enable crowdsec --now || die \
                "Не удалось запустить CrowdSec" \
                "  journalctl -u crowdsec --no-pager -n 30
  systemctl status crowdsec"
            log_ok "Сервис CrowdSec запущен"

            local BOUNCER_PKG=""
            if apt-cache show crowdsec-firewall-bouncer-nftables &>/dev/null; then
                BOUNCER_PKG="crowdsec-firewall-bouncer-nftables"
            elif apt-cache show crowdsec-firewall-bouncer-iptables &>/dev/null; then
                BOUNCER_PKG="crowdsec-firewall-bouncer-iptables"
            fi
            local BOUNCER_UNIT="crowdsec-firewall-bouncer"

            if [[ -z "$BOUNCER_PKG" ]]; then
                log_warn "Пакет firewall-боунсера не найден в репозиториях"
                log_warn "Установите вручную после завершения скрипта:"
                log_warn "  cscli bouncers list"
                log_warn "  https://docs.crowdsec.net/docs/bouncers/firewall/"
            else
                if pkg_installed "$BOUNCER_PKG"; then
                    log_ok "$BOUNCER_PKG уже установлен — пропускаем"
                else
                    log_info "Установка firewall-боунсера ($BOUNCER_PKG)..."
                    apt_wait apt-get install -y -q "$BOUNCER_PKG" || die \
                        "Ошибка при установке $BOUNCER_PKG" \
                        "  apt-get install -y $BOUNCER_PKG"
                    log_ok "Firewall-боунсер установлен: $BOUNCER_PKG"
                fi

                systemctl enable "$BOUNCER_UNIT" --now || die \
                    "Не удалось запустить $BOUNCER_UNIT" \
                    "  journalctl -u $BOUNCER_UNIT --no-pager -n 30"
                log_ok "CrowdSec firewall-bouncer запущен"
            fi

            CROWDSEC_ACTIVE=true
        fi

        mark_done crowdsec
    fi

    # ============================================================
    #  16. Автообновления (unattended-upgrades)
    # ============================================================
    section "Автоматические обновления безопасности"

    local AUTO_REBOOT="false"
    if step_done unattended; then
        log_ok "Шаг уже выполнен — пропускаем"
        AUTO_REBOOT=$(load_state auto_reboot "false")
    else
        if ! pkg_installed unattended-upgrades; then
            check_internet
            apt_wait apt-get install -y -q unattended-upgrades || die \
                "Ошибка при установке unattended-upgrades" \
                "  apt-get install -y unattended-upgrades"
            log_ok "unattended-upgrades установлен"
        else
            log_ok "unattended-upgrades уже установлен"
        fi

        cat > /etc/apt/apt.conf.d/20auto-upgrades << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
        log_ok "20auto-upgrades настроен"

        local UNATTENDED_CONF="/etc/apt/apt.conf.d/50unattended-upgrades"
        touch "$UNATTENDED_CONF"

        if ask_yn "Включить автоматическую перезагрузку в 04:00 при обновлении ядра?"; then
            AUTO_REBOOT="true"
        else
            AUTO_REBOOT="false"
        fi

        set_unattended_param "Unattended-Upgrade::Remove-Unused-Dependencies" "true"         "$UNATTENDED_CONF"
        set_unattended_param "Unattended-Upgrade::Automatic-Reboot"           "$AUTO_REBOOT" "$UNATTENDED_CONF"
        if [[ "$AUTO_REBOOT" == "true" ]]; then
            set_unattended_param "Unattended-Upgrade::Automatic-Reboot-Time" "04:00" "$UNATTENDED_CONF"
            log_ok "50unattended-upgrades настроен (автоперезагрузка в 04:00)"
        else
            log_ok "50unattended-upgrades настроен (без автоперезагрузки)"
        fi

        systemctl enable unattended-upgrades --now || die \
            "Не удалось включить unattended-upgrades" \
            "  systemctl enable unattended-upgrades --now"
        systemctl reload-or-restart unattended-upgrades || die \
            "Не удалось перезапустить unattended-upgrades" \
            "  systemctl restart unattended-upgrades"
        log_ok "unattended-upgrades запущен"

        save_state auto_reboot "$AUTO_REBOOT"
        mark_done unattended
    fi

    # ============================================================
    #  17. [Опционально] sudo без пароля
    # ============================================================
    section "sudo без пароля (опционально)"

    local NOPASSWD_ACTIVE=false
    local SUDOERS_FILE="/etc/sudoers.d/$username"

    if step_done sudo_nopasswd; then
        log_ok "Шаг уже выполнен — пропускаем"
        [ -f "$SUDOERS_FILE" ] && NOPASSWD_ACTIVE=true
    else
        log_warn "Некоторые сервисы (например, AmneziaVPN) требуют sudo без пароля"
        log_warn "при подключении по SSH-ключу."

        if [ -f "$SUDOERS_FILE" ]; then
            log_ok "Файл $SUDOERS_FILE уже существует — пропускаем"
            NOPASSWD_ACTIVE=true
        elif ask_yn "Разрешить $username выполнять sudo без пароля?"; then
            local SUDOERS_LINE="$username ALL=(ALL) NOPASSWD:ALL"
            local SUDOERS_TMP
            SUDOERS_TMP=$(mktemp)
            _TMPFILES+=("$SUDOERS_TMP")
            echo "$SUDOERS_LINE" > "$SUDOERS_TMP"

            if visudo -c -f "$SUDOERS_TMP" &>/dev/null; then
                install -m 0440 "$SUDOERS_TMP" "$SUDOERS_FILE"
                tmpfile_remove "$SUDOERS_TMP"
                log_ok "sudo без пароля активировано: $SUDOERS_FILE"
                log_warn "Отключить при необходимости: rm $SUDOERS_FILE"
                NOPASSWD_ACTIVE=true
            else
                die \
                    "visudo отклонил сгенерированное правило" \
                    "  Добавьте вручную:
  echo '$SUDOERS_LINE' > $SUDOERS_FILE
  chmod 0440 $SUDOERS_FILE"
            fi
        else
            log_ok "sudo без пароля не настраивается"
        fi

        mark_done sudo_nopasswd
    fi

    # ============================================================
    #  Удаление всех флагов шагов
    # ============================================================
    log_info "Удаляем флаги завершённых шагов..."
    rm -rf "$SETUP_DIR"
    log_ok "Флаги удалены"

    # ============================================================
    #  Итоговая сводка
    # ============================================================
    echo
    echo -e "${bold}${green}  ✅  Настройка сервера завершена!${plain}"
    echo -e "${bold}${green}════════════════════════════════════════${plain}"
    echo
    echo -e "${bold}${yellow}  Команда для подключения:${plain}"
    echo -e "${bold}${cyan}  ssh $username@<IP-сервера> -p $NEW_PORT${plain}"
    echo
    echo -e "${yellow}  Итоговые параметры:${plain}"
    echo -e "${blue}     ОС:                 ${bold}$OS_NAME $OS_VERSION${plain}"
    echo -e "${blue}     Пользователь:       ${bold}$username${plain}"
    echo -e "${blue}     SSH порт:           ${bold}$NEW_PORT/tcp${plain}"
    if [[ "$UFW_SSH_MODE" == "any" ]]; then
        echo -e "${blue}     UFW SSH-доступ:     с любого IP${plain}"
    else
        echo -e "${blue}     UFW SSH-доступ:     только с ${bold}$UFW_SSH_MODE${plain}"
    fi
    if [[ "$BASE_UTILS_INSTALLED" == true ]]; then
        echo -e "${blue}     Базовые утилиты:    установлены${plain}"
    else
        echo -e "${blue}     Базовые утилиты:    пропущены${plain}"
    fi
    if [[ "$SWAP_ACTIVE" == true ]]; then
        echo -e "${blue}     Swap:               активен${plain}"
    else
        echo -e "${blue}     Swap:               не настроен${plain}"
    fi
    if [[ "$JOURNALD_LIMITED" == true ]]; then
        echo -e "${blue}     Лимит journald:     200M${plain}"
    else
        echo -e "${blue}     Лимит journald:     по умолчанию${plain}"
    fi
    if [[ "$BBR_ACTIVE" == true ]]; then
        echo -e "${blue}     TCP BBR:            активен${plain}"
    else
        echo -e "${blue}     TCP BBR:            не включён${plain}"
    fi
    if [[ "$CROWDSEC_ACTIVE" == true ]]; then
        echo -e "${blue}     CrowdSec:           активен${plain}"
    else
        echo -e "${blue}     CrowdSec:           не установлен${plain}"
    fi
    if [[ "$AUTO_REBOOT" == "true" ]]; then
        echo -e "${blue}     Авто-обновления:    включены (перезагрузка в 04:00)${plain}"
    else
        echo -e "${blue}     Авто-обновления:    включены (без автоперезагрузки)${plain}"
    fi
    if [[ "$NOPASSWD_ACTIVE" == true ]]; then
        echo -e "${blue}     sudo без пароля:    ${bold}включено${plain}"
    else
        echo -e "${blue}     sudo без пароля:    не настроено${plain}"
    fi
    if [[ -n "${MAIN_CONFIG_BACKUP:-}" && -f "$MAIN_CONFIG_BACKUP" ]]; then
        echo -e "${blue}     Бэкап sshd_config:  $MAIN_CONFIG_BACKUP${plain}"
    fi
    echo
    echo -e "${yellow}  ⚠  Не закрывайте эту сессию, пока не проверите"
    echo -e "     подключение с новыми параметрами!${plain}"
    echo
}

if [[ "${VPS_SETUP_SOURCE_ONLY:-0}" != "1" ]]; then
    main "$@"
fi
