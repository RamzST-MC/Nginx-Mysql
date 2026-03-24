#!/bin/bash

# ============================================================
#  Скрипт установки phpMyAdmin для Nginx
#  Підтримка: Ubuntu 20.04 / 22.04 / 24.04, Debian 11/12
# ============================================================

set -e

# --- Кольори ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()    { echo -e "${GREEN}[INFO]${NC} $1"; }
warning() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# --- Перевірка root ---
[[ $EUID -ne 0 ]] && error "Запустіть скрипт від root: sudo bash $0"

# ============================================================
# Параметри (змінюйте за потреби)
# ============================================================
PMA_VERSION="5.2.1"
PMA_DIR="/var/www/phpmyadmin"
PMA_URL="https://files.phpmyadmin.net/phpMyAdmin/${PMA_VERSION}/phpMyAdmin-${PMA_VERSION}-all-languages.tar.gz"
PHP_SOCK=""                      # буде визначено автоматично

# ============================================================
# 1. Оновлення пакетів
# ============================================================
info "Оновлення списку пакетів..."
apt-get update -qq

# ============================================================
# 2. Встановлення залежностей
# ============================================================
info "Встановлення Nginx, PHP та розширень..."
apt-get install -y -qq \
    nginx \
    php-fpm \
    php-mysql \
    php-mbstring \
    php-zip \
    php-gd \
    php-json \
    php-curl \
    php-xml \
    wget \
    curl \
    tar

# ============================================================
# Автоматичне визначення IP адреси сервера
# ============================================================
info "Визначення IP адреси сервера..."

# 1. Спробуємо отримати зовнішній (публічний) IP
SERVER_NAME=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null \
           || curl -s --max-time 5 https://ifconfig.me 2>/dev/null \
           || curl -s --max-time 5 https://icanhazip.com 2>/dev/null)

# 2. Якщо зовнішній IP не вдалося отримати — беремо локальний IP
if [[ -z "$SERVER_NAME" || ! "$SERVER_NAME" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    warning "Не вдалося отримати публічний IP, використовуємо локальний..."
    SERVER_NAME=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}' \
               || hostname -I | awk '{print $1}')
fi

# 3. Якщо зовсім нічого — fallback на localhost
if [[ -z "$SERVER_NAME" ]]; then
    warning "IP не визначено, використовується localhost"
    SERVER_NAME="localhost"
fi

info "IP сервера: ${YELLOW}${SERVER_NAME}${NC}"

# ============================================================
# 3. Визначення сокету PHP-FPM
# ============================================================
info "Пошук PHP-FPM сокету..."
PHP_SOCK=$(find /run/php/ -name "php*-fpm.sock" 2>/dev/null | sort -V | tail -1)

if [[ -z "$PHP_SOCK" ]]; then
    # Запускаємо PHP-FPM і шукаємо знову
    PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
    systemctl enable "php${PHP_VER}-fpm" --quiet
    systemctl start  "php${PHP_VER}-fpm"
    PHP_SOCK="/run/php/php${PHP_VER}-fpm.sock"
fi

info "PHP-FPM сокет: ${PHP_SOCK}"

# ============================================================
# 4. Завантаження та розпакування phpMyAdmin
# ============================================================
info "Завантаження phpMyAdmin ${PMA_VERSION}..."
TMP_DIR=$(mktemp -d)
wget -q --show-progress -O "${TMP_DIR}/pma.tar.gz" "$PMA_URL"

info "Розпакування..."
tar -xzf "${TMP_DIR}/pma.tar.gz" -C "${TMP_DIR}"
rm -rf "$PMA_DIR"
mv "${TMP_DIR}/phpMyAdmin-${PMA_VERSION}-all-languages" "$PMA_DIR"
rm -rf "$TMP_DIR"

# ============================================================
# 5. Налаштування phpMyAdmin (config.inc.php)
# ============================================================
info "Генерація конфігурації phpMyAdmin..."
BLOWFISH_SECRET=$(openssl rand -base64 32)

cat > "${PMA_DIR}/config.inc.php" <<EOF
<?php
\$cfg['blowfish_secret'] = '${BLOWFISH_SECRET}';

\$i = 0;
\$i++;
\$cfg['Servers'][\$i]['auth_type']     = 'cookie';
\$cfg['Servers'][\$i]['host']          = '127.0.0.1';
\$cfg['Servers'][\$i]['compress']      = false;
\$cfg['Servers'][\$i]['AllowNoPassword'] = false;

\$cfg['UploadDir'] = '';
\$cfg['SaveDir']   = '';
\$cfg['TempDir']   = '/tmp/phpmyadmin';
EOF

mkdir -p /tmp/phpmyadmin

# ============================================================
# 6. Права доступу
# ============================================================
info "Встановлення прав доступу..."
chown -R www-data:www-data "$PMA_DIR"
find "$PMA_DIR" -type d -exec chmod 750 {} \;
find "$PMA_DIR" -type f -exec chmod 640 {} \;

# ============================================================
# 7. Конфігурація Nginx
# ============================================================
info "Створення Nginx конфігурації..."
cat > /etc/nginx/sites-available/phpmyadmin <<EOF
server {
    listen 80;
    server_name ${SERVER_NAME};

    root ${PMA_DIR};
    index index.php index.html;

    # Доступ лише з локальної мережі (розкоментуйте за потреби)
    # allow 127.0.0.1;
    # allow 192.168.0.0/24;
    # deny all;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ~ \.php$ {
        include         snippets/fastcgi-php.conf;
        fastcgi_pass    unix:${PHP_SOCK};
        fastcgi_param   SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        include         fastcgi_params;
    }

    # Забороняємо доступ до службових файлів
    location ~ /\. {
        deny all;
    }

    location ~* \.(log|sql|bak|sh|env)$ {
        deny all;
    }

    # Логи
    access_log /var/log/nginx/phpmyadmin_access.log;
    error_log  /var/log/nginx/phpmyadmin_error.log;
}
EOF

# Активуємо сайт
ln -sf /etc/nginx/sites-available/phpmyadmin \
        /etc/nginx/sites-enabled/phpmyadmin

# ============================================================
# 8. Перевірка та перезапуск Nginx
# ============================================================
info "Перевірка конфігурації Nginx..."
nginx -t

info "Перезапуск Nginx..."
systemctl reload nginx

# ============================================================
# 9. Підсумок
# ============================================================
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}  phpMyAdmin успішно встановлено!${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "  URL:      ${YELLOW}http://${SERVER_NAME}/index.php${NC}"
echo -e "  Директорія: ${YELLOW}${PMA_DIR}${NC}"
echo -e "  Конфіг Nginx: ${YELLOW}/etc/nginx/sites-available/phpmyadmin${NC}"
echo ""
echo -e "${RED}  ⚠ ВАЖЛИВО:${NC}"
echo -e "  1. Переконайтесь, що MySQL/MariaDB встановлено та запущено."
echo -e "  2. Для продакшн середовища обмежте доступ по IP (allow/deny в Nginx)."
echo -e "  3. Розгляньте використання HTTPS (Let's Encrypt / Certbot)."
echo ""
