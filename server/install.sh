#!/usr/bin/env bash
# 黃金瞳 GoldenEyes — VPS 一鍵安裝（Ubuntu 24.04）
# 用法（以 root 登入 VPS 後）：
#   curl -fsSL https://raw.githubusercontent.com/jnweason/goldeneyes-app/main/server/install.sh | bash
# 可重複執行：已安裝的部分會保留（資料庫密碼、資料不會被覆蓋）
set -Eeuo pipefail
trap 'echo "✗ 安裝失敗：第 $LINENO 行（$BASH_COMMAND）" >&2' ERR
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
# 整個腳本包在 main 函式裡：以 curl | bash 執行時，bash 會先讀完整份腳本，避免安裝過程中的指令讀走後續內容
main() {
REPO="jnweason/goldeneyes-app"
IP="$(curl -fsS4 --max-time 8 https://api.ipify.org || hostname -I | awk '{print $1}')"
DOMAIN="${GE_DOMAIN:-$(echo "$IP" | tr . -).sslip.io}"
WEB=/var/www/html/goldeneyes
ETC=/etc/goldeneyes
say() { echo -e "\n\033[1;33m▶ $*\033[0m"; }
[ "$(id -u)" = 0 ] || { echo "請用 root 執行"; exit 1; }

say "黃金瞳 VPS 安裝：網址 https://$DOMAIN/goldeneyes/"
hostnamectl set-hostname goldeneyes 2>/dev/null || true
grep -q "goldeneyes" /etc/hosts || echo "127.0.1.1 goldeneyes" >> /etc/hosts

say "1/9 系統更新與套件安裝（約 3–6 分鐘）"
apt-get update -y
[ -n "${GE_SKIP_UPGRADE:-}" ] || apt-get -o Dpkg::Options::=--force-confold upgrade -y
apt-get install -y nginx mariadb-server php8.3-fpm php8.3-mysql php8.3-mbstring php8.3-curl php8.3-xml php8.3-zip php8.3-opcache \
  nodejs certbot python3-certbot-nginx ufw fail2ban unattended-upgrades rsync curl tar gzip

say "2/9 記憶體交換空間（2GB 主機建議）"
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  grep -q /swapfile /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
fi
sysctl -w vm.swappiness=10 >/dev/null; grep -q swappiness /etc/sysctl.conf || echo "vm.swappiness=10" >> /etc/sysctl.conf

say "3/9 資料庫（MariaDB）"
cat > /etc/mysql/mariadb.conf.d/60-goldeneyes.cnf <<'EOF'
[mysqld]
innodb_buffer_pool_size = 192M
performance_schema = OFF
max_connections = 60
skip-name-resolve
EOF
systemctl enable -q mariadb; systemctl restart mariadb
mkdir -p $ETC && chmod 700 $ETC
if [ ! -f $ETC/db.pass ]; then head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > $ETC/db.pass; fi
DBPASS="$(cat $ETC/db.pass)"
mysql -e "CREATE DATABASE IF NOT EXISTS goldeneyes CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'goldeneyes'@'localhost' IDENTIFIED BY '$DBPASS';
ALTER USER 'goldeneyes'@'localhost' IDENTIFIED BY '$DBPASS';
GRANT ALL PRIVILEGES ON goldeneyes.* TO 'goldeneyes'@'localhost'; FLUSH PRIVILEGES;"

say "4/9 PHP 效能設定"
PF=/etc/php/8.3/fpm/pool.d/www.conf
sed -i 's/^pm = .*/pm = dynamic/; s/^pm.max_children = .*/pm.max_children = 12/; s/^pm.start_servers = .*/pm.start_servers = 3/; s/^pm.min_spare_servers = .*/pm.min_spare_servers = 2/; s/^pm.max_spare_servers = .*/pm.max_spare_servers = 5/' $PF
cat > /etc/php/8.3/fpm/conf.d/90-goldeneyes.ini <<'EOF'
opcache.enable=1
opcache.memory_consumption=64
opcache.validate_timestamps=1
opcache.revalidate_freq=2
expose_php=Off
upload_max_filesize=8M
post_max_size=8M
date.timezone=Asia/Taipei
EOF
systemctl enable -q php8.3-fpm; systemctl restart php8.3-fpm

say "5/9 即時推播伺服器"
[ -f $ETC/push.secret ] || head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > $ETC/push.secret
echo "GE_PUSH_SECRET=$(cat $ETC/push.secret)" > $ETC/push.env; chmod 600 $ETC/push.env
mkdir -p /opt/goldeneyes/push
cat > /etc/systemd/system/ge-push.service <<'EOF'
[Unit]
Description=GoldenEyes realtime push
After=network.target
[Service]
EnvironmentFile=/etc/goldeneyes/push.env
ExecStart=/usr/bin/node /opt/goldeneyes/push/ge-push.js
Restart=always
RestartSec=2
DynamicUser=yes
MemoryMax=200M
NoNewPrivileges=yes
[Install]
WantedBy=multi-user.target
EOF

say "6/9 網站伺服器（nginx）"
cat > /etc/nginx/sites-available/goldeneyes <<EOF
server {
    listen 80; listen [::]:80;
    server_name $DOMAIN $IP;
    root /var/www/html;
    index index.html index.php;
    client_max_body_size 8m;
    server_tokens off;
    gzip on; gzip_comp_level 5; gzip_min_length 512;
    gzip_types text/css application/javascript text/javascript application/json application/wasm image/svg+xml application/manifest+json;
    location = / { return 302 /goldeneyes/; }
    location ~ ^/goldeneyes/api/(config|lib|schema|ext)\.php\$ { return 404; }
    location = /goldeneyes/install.php { return 404; }
    location ~ /\. { return 404; }
    location /goldeneyes/ws {
        proxy_pass http://127.0.0.1:8090/ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s; proxy_send_timeout 3600s;
    }
    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
    }
    location = /goldeneyes/sw.js { add_header Cache-Control "no-cache"; }
    location ~* \.mjs\$ { types { } default_type text/javascript; expires 30d; }
    location ~* \.(js|css|png|wasm|tflite|webmanifest)\$ { expires 30d; add_header Cache-Control "public"; }
}
EOF
ln -sf /etc/nginx/sites-available/goldeneyes /etc/nginx/sites-enabled/goldeneyes
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl enable -q nginx && systemctl restart nginx

say "7/9 下載黃金瞳網站與推播程式"
cat > /usr/local/bin/ge-update <<'EOF'
#!/usr/bin/env bash
# 黃金瞳：從 GitHub 更新網站與推播伺服器（保留 api/config.php 與所有資料）
set -Eeuo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -fsSL "https://codeload.github.com/jnweason/goldeneyes-app/tar.gz/main" | tar xz -C "$T"
SRC="$T/goldeneyes-app-main"
mkdir -p /var/www/html/goldeneyes
rsync -a --delete --exclude 'api/config.php' --exclude 'install.php' "$SRC/web/goldeneyes/" /var/www/html/goldeneyes/
chown -R www-data:www-data /var/www/html/goldeneyes
find /var/www/html/goldeneyes -type d -exec chmod 755 {} + ; find /var/www/html/goldeneyes -type f -exec chmod 644 {} +
chmod 640 /var/www/html/goldeneyes/api/config.php 2>/dev/null || true
install -m 644 "$SRC/server/push/ge-push.js" /opt/goldeneyes/push/ge-push.js
systemctl daemon-reload; systemctl enable -q ge-push; systemctl restart ge-push
systemctl reload php8.3-fpm
V=$(grep -o "GE_VERSION = '[^']*'" /var/www/html/goldeneyes/api/lib.php | cut -d"'" -f2)
echo "✓ 已更新到黃金瞳 $V"
EOF
chmod 755 /usr/local/bin/ge-update
/usr/local/bin/ge-update
if [ ! -f $WEB/api/config.php ]; then
  cat > $WEB/api/config.php <<EOF
<?php
// 由 install.sh 產生，請勿公開
return [
    'dsn' => 'mysql:host=localhost;dbname=goldeneyes;charset=utf8mb4',
    'user' => 'goldeneyes',
    'pass' => '$DBPASS',
    'push' => ['notify' => 'http://127.0.0.1:8090/notify', 'secret' => '$(cat $ETC/push.secret)', 'public' => 'wss://$DOMAIN/goldeneyes/ws'],
];
EOF
fi
chown www-data:www-data $WEB/api/config.php; chmod 640 $WEB/api/config.php
# 建立資料表
curl -fsS -X POST -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1/goldeneyes/api/?a=ping" -H "Host: $DOMAIN" >/dev/null || true

say "8/9 HTTPS 憑證（Let's Encrypt）、防火牆、自動更新、每日備份"
ufw allow OpenSSH >/dev/null; ufw allow 'Nginx Full' >/dev/null; ufw --force enable >/dev/null
if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect; then
  echo "✓ HTTPS 已啟用"
else
  echo "⚠ 憑證申請失敗（可能是暫時性限制），稍後可執行：certbot --nginx -d $DOMAIN --redirect"
fi
systemctl enable -q --now fail2ban
dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true
mkdir -p /var/backups/goldeneyes && chmod 700 /var/backups/goldeneyes
cat > /etc/cron.daily/goldeneyes-backup <<'EOF'
#!/bin/sh
# 每日備份黃金瞳資料庫，保留 7 天
mysqldump --single-transaction --quick goldeneyes | gzip > /var/backups/goldeneyes/db-$(date +%F).sql.gz
find /var/backups/goldeneyes -name 'db-*.sql.gz' -mtime +7 -delete
EOF
chmod 755 /etc/cron.daily/goldeneyes-backup
cat > /usr/local/bin/ge-import <<'EOF'
#!/usr/bin/env bash
# 匯入從舊主機（phpMyAdmin）匯出的 .sql 檔：ge-import 檔案.sql
set -Eeuo pipefail
[ -f "${1:-}" ] || { echo "用法：ge-import 檔案.sql"; exit 1; }
/etc/cron.daily/goldeneyes-backup || true
for t in $(mysql -N goldeneyes -e 'SHOW TABLES'); do mysql goldeneyes -e "SET FOREIGN_KEY_CHECKS=0; DROP TABLE \`$t\`"; done
case "$1" in *.gz) gunzip -c "$1" | mysql goldeneyes ;; *) mysql goldeneyes < "$1" ;; esac
curl -fsS -X POST -d '{}' http://127.0.0.1/goldeneyes/api/?a=ping >/dev/null || true
echo "✓ 匯入完成（匯入前的資料已備份在 /var/backups/goldeneyes）"
EOF
chmod 755 /usr/local/bin/ge-import

say "9/9 檢查"
sleep 1
PING=$(curl -fsS -X POST -d '{}' "https://$DOMAIN/goldeneyes/api/?a=ping" 2>/dev/null || curl -fsS -X POST -d '{}' "http://127.0.0.1/goldeneyes/api/?a=ping" -H "Host: $DOMAIN" || echo '失敗')
echo "API：$PING"
echo "推播：$(curl -fsS http://127.0.0.1:8090/status || echo '未啟動')"
echo
echo "════════════════════════════════════════"
echo " 黃金瞳已安裝完成"
echo " 網站：https://$DOMAIN/goldeneyes/"
echo " App 伺服器網址：https://$DOMAIN/goldeneyes/"
echo " 更新網站：ge-update　　匯入舊資料：ge-import 檔案.sql"
echo "════════════════════════════════════════"
}
main "$@"
