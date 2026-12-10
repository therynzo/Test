#!/usr/bin/env bash
# Jar Builder: one-shot installer and fixer for Ubuntu. Safe to run again and again.
# Usage:  sudo bash fix.sh you@email.com        (the email is optional)
#         DOMAIN=other.domain.com sudo -E bash fix.sh
set -u
DOMAIN="${DOMAIN:-jar.lilys.bond}"
EMAIL="${1:-}"
APP=jar-builder
PORT=3000
LOG=/var/log/jarbuilder-fix.log

[ "$(id -u)" = 0 ] || exec sudo -E bash "$0" "$@"
: > "$LOG"
step(){ printf '\n\033[1;36m> %s\033[0m\n' "$*"; }
ok(){   printf '  \033[32mOK  %s\033[0m\n' "$*"; }
warn(){ printf '  \033[33m!!  %s\033[0m\n' "$*"; }
bad(){  printf '  \033[31mXX  %s\033[0m\n' "$*"; }
run(){ "$@" >>"$LOG" 2>&1; }
die(){ bad "$*"; echo "  Details: tail -n 40 $LOG"; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------- 1. files
step "1/8 Finding the Jar Builder files"
for z in /root/Test /home/*/Test "$PWD"; do
  if [ -f "$z/jar-builder.zip" ]; then
    ( cd "$z" && { git pull -q >>"$LOG" 2>&1 || true; } && unzip -oq jar-builder.zip ) >>"$LOG" 2>&1
  fi
done
APP_DIR=""
for d in /root/Test/jar-builder /home/*/Test/jar-builder "$PWD/jar-builder" "$PWD"; do
  if [ -f "$d/server.js" ] && [ -f "$d/builder.js" ]; then APP_DIR="$d"; break; fi
done
[ -n "$APP_DIR" ] || die "Could not find server.js. Run this from the folder that has jar-builder.zip (cd ~/Test)."
ok "Using $APP_DIR"

# ---------------------------------------------------------------- 2. packages
step "2/8 Installing what is needed (first run takes a few minutes)"
run apt-get update -y
for p in curl unzip zip ca-certificates openssl psmisc git nginx docker.io certbot python3-certbot-nginx; do
  dpkg -s "$p" >/dev/null 2>&1 || run apt-get install -y "$p"
done
NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$NODE_MAJOR" -lt 18 ]; then
  curl -fsSL https://deb.nodesource.com/setup_20.x 2>>"$LOG" | bash - >>"$LOG" 2>&1
  run apt-get install -y nodejs
fi
command -v pm2 >/dev/null 2>&1 || run npm install -g pm2
run systemctl enable --now docker
run systemctl enable --now nginx
if command -v node >/dev/null && command -v pm2 >/dev/null && command -v nginx >/dev/null && command -v docker >/dev/null; then
  ok "node $(node -v), pm2, nginx and docker are installed"
else
  die "A required program failed to install."
fi

# ---------------------------------------------------------------- 3. npm
step "3/8 Installing the website packages"
run bash -c "cd '$APP_DIR' && npm install --omit=dev" || die "npm install failed"
ok "Packages ready"

# ---------------------------------------------------------------- 4. docker image
step "4/8 Checking the build sandbox (Docker image)"
if docker image inspect mc-jar-sandbox >/dev/null 2>&1; then
  ok "Sandbox image already exists"
else
  warn "Building the sandbox image (5 to 10 minutes)..."
  run bash -c "cd '$APP_DIR' && docker build -t mc-jar-sandbox ." || die "Docker image build failed"
  ok "Sandbox image built"
fi

# ---------------------------------------------------------------- 5. app
step "5/8 Starting the website"
run pm2 delete "$APP"
if ss -tln 2>/dev/null | grep -q ":$PORT "; then
  warn "Port $PORT is busy, freeing it"
  run fuser -k "$PORT"/tcp
  sleep 2
fi
run bash -c "cd '$APP_DIR' && USE_DOCKER=1 PORT=$PORT pm2 start server.js --name $APP" || die "pm2 could not start the app"
run pm2 save
run pm2 startup systemd -u "$(id -un)" --hp "$HOME"
run pm2 save
UP=0
for i in $(seq 1 20); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/)" = 200 ]; then UP=1; break; fi
  sleep 1
done
if [ "$UP" != 1 ]; then
  pm2 logs "$APP" --lines 15 --nostream 2>&1 | cut -c1-200
  die "The app did not start. See the log lines above."
fi
ok "Website is running on port $PORT"

# ---------------------------------------------------------------- 6. nginx
step "6/8 Setting up Nginx for $DOMAIN"
rm -f /etc/nginx/conf.d/jarbuilder-limits.conf
mkdir -p /etc/nginx/snippets /etc/ssl/jarbuilder
cat > /etc/nginx/snippets/jarbuilder-proxy.conf <<'PROXY_END'
client_max_body_size 60m;
location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 900s;
    proxy_send_timeout 900s;
}
PROXY_END
if [ ! -f /etc/ssl/jarbuilder/key.pem ]; then
  run openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/jarbuilder/key.pem -out /etc/ssl/jarbuilder/cert.pem -subj "/CN=$DOMAIN"
fi

write_conf(){  # $1 = certificate file, $2 = key file
cat > /etc/nginx/sites-available/jarbuilder <<CONF_END
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    include /etc/nginx/snippets/jarbuilder-proxy.conf;
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;
    ssl_certificate $1;
    ssl_certificate_key $2;
    include /etc/nginx/snippets/jarbuilder-proxy.conf;
}
CONF_END
}

# disable any other config that also claims this domain (it would win or conflict)
for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*; do
  [ -e "$f" ] || continue
  case "$f" in */sites-enabled/jarbuilder) continue;; esac
  if grep -qE "server_name[^;]*[[:space:]]$DOMAIN[[:space:];]" "$f" 2>/dev/null; then
    warn "Disabling an old config that also uses $DOMAIN: $f"
    if [ -L "$f" ]; then rm -f "$f"; else mv "$f" "$f.disabled-by-fix"; fi
  fi
done

write_conf /etc/ssl/jarbuilder/cert.pem /etc/ssl/jarbuilder/key.pem
ln -sf /etc/nginx/sites-available/jarbuilder /etc/nginx/sites-enabled/jarbuilder
if ! nginx -t >>"$LOG" 2>&1; then
  nginx -t 2>&1 | tail -n 5
  die "Nginx config test failed"
fi
run systemctl reload nginx
ok "Nginx now sends $DOMAIN to the website (60 MB uploads allowed)"

# real HTTPS certificate (optional; the self-signed one also works with Cloudflare 'Full')
if [ ! -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
  if [ -n "$EMAIL" ]; then
    run certbot certonly --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --keep-until-expiring
  else
    run certbot certonly --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring
  fi
fi
if [ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
  write_conf "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" "/etc/letsencrypt/live/$DOMAIN/privkey.pem"
  if nginx -t >>"$LOG" 2>&1; then
    run systemctl reload nginx
    ok "Real HTTPS certificate installed"
  else
    write_conf /etc/ssl/jarbuilder/cert.pem /etc/ssl/jarbuilder/key.pem
    run systemctl reload nginx
    warn "Kept the self-signed certificate"
  fi
else
  warn "Could not get a free certificate, using a self-signed one. In Cloudflare set SSL/TLS to 'Full' (not 'Full (strict)')."
fi

# ---------------------------------------------------------------- 7. firewall
step "7/8 Firewall"
if ufw status 2>/dev/null | grep -q "Status: active"; then
  run ufw allow 80/tcp
  run ufw allow 443/tcp
  run ufw allow "$PORT"/tcp
  ok "Ports 80, 443 and $PORT are open"
else
  ok "ufw is not active, nothing to open"
fi

# ---------------------------------------------------------------- 8. tests
step "8/8 Testing uploads"
mkdir -p /tmp/jb && cd /tmp/jb || exit 1
echo hi > a.txt && rm -f t.zip big.zip && zip -q t.zip a.txt
head -c 8000000 /dev/urandom > x.bin && zip -q big.zip x.bin
code(){ curl -sk -m 40 -o /dev/null -w '%{http_code}' "$@"; }
FAILED=0
chk(){ if [ "$2" = 200 ]; then ok "$1: 200"; else bad "$1: $2 (want 200)"; FAILED=1; fi; }
chk "App directly on port $PORT" "$(code -F zip=@/tmp/jb/t.zip http://127.0.0.1:$PORT/api/build)"
chk "Nginx on port 80" "$(code -H "Host: $DOMAIN" -F zip=@/tmp/jb/t.zip http://127.0.0.1/api/build)"
chk "Nginx HTTPS, 8 MB upload" "$(code --resolve $DOMAIN:443:127.0.0.1 -F zip=@/tmp/jb/big.zip https://$DOMAIN/api/build)"
PUB=$(code -A "Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36" -F zip=@/tmp/jb/big.zip https://$DOMAIN/api/build)
chk "Public https://$DOMAIN, 8 MB upload" "$PUB"

echo
if [ "$FAILED" = 0 ]; then
  printf '\033[1;32mALL GOOD. Open https://%s on your phone and upload your zip.\033[0m\n' "$DOMAIN"
else
  printf '\033[1;31mSomething still fails.\033[0m\n'
  case "$PUB" in
    403|429|1020)
      echo "Your server is fine. Cloudflare is blocking the upload (code $PUB)."
      echo "In Cloudflare, open your domain, then:"
      echo "  1. Security > Events: find the blocked request to /api/build and note its rule."
      echo "  2. Security > WAF > Custom rules > Create rule:"
      echo "       Hostname equals $DOMAIN  ->  action: Skip (tick all options)  -> Deploy"
      echo "  3. SSL/TLS > Overview: set the mode to Full."
      echo "Quick test: DNS > tap the orange cloud on the 'jar' record so it turns grey, wait 2 minutes, try again."
      ;;
    000)
      echo "The domain does not reach this server. In Cloudflare DNS the 'jar' record must be an A record pointing to: $(curl -s -m 8 ifconfig.me)"
      ;;
    50?|52?)
      echo "Cloudflare cannot reach your server. Set SSL/TLS to 'Full' and open ports 80 and 443 in your hosting provider's firewall panel."
      ;;
    *)
      echo "Send me the lines above and the output of:  tail -n 30 $LOG"
      ;;
  esac
fi
echo
echo "Useful: pm2 logs $APP --lines 30 --nostream    |    full fix log: $LOG"
