#!/usr/bin/env bash
# =====================================================================
#  MotoRide ALL-IN-ONE deploy
#
#  Naya blank server (Ubuntu 22.04 ya 24.04):
#      ./deploy.sh 1.2.3.4
#      ./deploy.sh 1.2.3.4 --from root@OLD_IP     # purana DB + media bhi le aao
#
#  Roz ka deploy (code update):
#      ./deploy.sh                                 # DEFAULT_SERVER par
#
#  Dry run:      DRY_RUN=1 ./deploy.sh
#  Setup dobara: FORCE_SETUP=1 ./deploy.sh
#  Settings.py server par overwrite karni ho: SYNC_SETTINGS=1 ./deploy.sh
#  Purana data dobara import: FORCE_IMPORT=1 ./deploy.sh X --from OLD
# =====================================================================
set -euo pipefail

# ----------------------------- CONFIG --------------------------------
DEFAULT_SERVER="root@161.97.186.110"
REMOTE_DIR="/var/www/MotoTaxi"
SERVICE="mototaxi"
DB_NAME="motoride"
DB_USER="motoride_user"
OLD_DB="${OLD_DB:-motoride}"                 # purane server par DB ka naam
OLD_DIR="${OLD_DIR:-/var/www/MotoTaxi}"      # purane server par project folder
# ---------------------------------------------------------------------

SERVER="$DEFAULT_SERVER"
OLD_SERVER="${OLD_SERVER:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --from) OLD_SERVER="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) SERVER="$1"; shift ;;
  esac
done
[[ "$SERVER" == *@* ]] || SERVER="root@$SERVER"
[ -z "$OLD_SERVER" ] || { [[ "$OLD_SERVER" == *@* ]] || OLD_SERVER="root@$OLD_SERVER"; }
HOST="${SERVER#*@}"

SSH_OPTS="-o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPath=/tmp/mototaxi-ssh-%r@%h:%p -o ControlPersist=300"
ssh_run() { ssh $SSH_OPTS "$SERVER" "$@" </dev/null; }
ssh_put() { ssh $SSH_OPTS "$SERVER" "cat > $1"; }

cd "$(dirname "$0")"

# ---- auto-detect: websockets (daphne) / redis ------------------------
MODE="gunicorn"
if grep -qiE "daphne|uvicorn" requirements.txt 2>/dev/null \
   || grep -qE "ASGI_APPLICATION|CHANNEL_LAYERS" motoride/settings.py 2>/dev/null; then
  MODE="daphne"
fi
USE_REDIS=0
if grep -qi "redis" motoride/settings.py requirements.txt 2>/dev/null; then USE_REDIS=1; fi

echo "Server: $SERVER | mode: $MODE | redis: $USE_REDIS"

# ======================= REMOTE: BOOTSTRAP ============================
bootstrap_script() { cat <<'EOS'
set -euo pipefail
REMOTE_DIR=$1; DB_NAME=$2; DB_USER=$3; USE_REDIS=$4; FORCE=$5
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT="apt-get -o DPkg::Lock::Timeout=900 -y -q"

if [ -f "$REMOTE_DIR/.bootstrapped" ] && [ "$FORCE" != 1 ]; then
  echo "   (server pehle se setup hai, skip)"; exit 0
fi

[ "$(uname -m)" = "x86_64" ] || { echo "ERROR: server x86_64 nahi hai, .so files nahi chalengi"; exit 1; }

echo "-- system packages"
$APT update
$APT install software-properties-common ca-certificates curl gnupg lsb-release rsync nginx \
  build-essential libpq-dev gdal-bin libgdal-dev libgeos-dev libproj-dev binutils openssl sudo

echo "-- python 3.12"
if ! apt-cache show python3.12 >/dev/null 2>&1; then
  add-apt-repository -y ppa:deadsnakes/ppa
  $APT update
fi
$APT install python3.12 python3.12-venv python3.12-dev

echo "-- postgresql 16 + postgis"
CODENAME=$(lsb_release -cs)
install -d /usr/share/postgresql-common/pgdg
curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc
echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list
$APT update
$APT install postgresql-16 postgresql-16-postgis-3

# purane (<15) khali clusters hatao, data ho to ruk jao
pg_lsclusters -h | awk '$1<15{print $1" "$2" "$3}' | while read -r v n p; do
  cnt=$(sudo -u postgres psql -p "$p" -Atc "select count(*) from pg_database where datname not in ('postgres','template0','template1')")
  if [ "$cnt" != "0" ]; then echo "ERROR: PostgreSQL $v mein data hai, auto-drop nahi kiya"; exit 1; fi
  pg_dropcluster --stop "$v" "$n"
done
P16=$(pg_lsclusters -h | awk '$1==16{print $3}')
if [ "$P16" != "5432" ]; then
  if [ -n "$P16" ]; then pg_dropcluster --stop 16 main; fi
  pg_createcluster 16 main --start
fi
systemctl enable --now postgresql

echo "-- database"
PASS_FILE=/root/.mototaxi_db_pass
if [ ! -s "$PASS_FILE" ]; then openssl rand -hex 16 > "$PASS_FILE"; chmod 600 "$PASS_FILE"; fi
PASS=$(cat "$PASS_FILE")
sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" | grep -q 1 \
  || sudo -u postgres psql -c "CREATE USER $DB_USER"
sudo -u postgres psql -c "ALTER USER $DB_USER WITH SUPERUSER PASSWORD '$PASS'"
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1 \
  || sudo -u postgres createdb -O "$DB_USER" "$DB_NAME"
sudo -u postgres psql -d "$DB_NAME" -c "CREATE EXTENSION IF NOT EXISTS postgis"

if [ "$USE_REDIS" = 1 ]; then
  echo "-- redis"
  $APT install redis-server
  systemctl enable --now redis-server
fi

echo "-- project folder + venv"
mkdir -p "$REMOTE_DIR/media" "$REMOTE_DIR/driver_documents" "$REMOTE_DIR/vehicle_documents"
cd "$REMOTE_DIR"
[ -x venv/bin/python ] || python3.12 -m venv venv
venv/bin/pip install -q --upgrade pip gunicorn

if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 22/tcp; ufw allow 80/tcp; ufw allow 443/tcp
fi

touch "$REMOTE_DIR/.bootstrapped"
echo "-- bootstrap done"
EOS
}

# ======================= REMOTE: FINALIZE =============================
finalize_script() { cat <<'EOS'
set -euo pipefail
REMOTE_DIR=$1; SERVICE=$2; DB_NAME=$3; DB_USER=$4; HOST=$5; MODE=$6
cd "$REMOTE_DIR"
PASS=$(cat /root/.mototaxi_db_pass)
SETTINGS=motoride/settings.py
[ -f "$SETTINGS" ] || { echo "ERROR: $SETTINGS server par nahi hai"; exit 1; }

echo "-- settings auto-config (DB, ALLOWED_HOSTS)"
sed -i '/# >>> deploy.sh auto-config >>>/,/# <<< deploy.sh auto-config <<</d' "$SETTINGS"
cat >> "$SETTINGS" <<PYEOF

# >>> deploy.sh auto-config >>>
from pathlib import Path as _P
_BASE = _P(__file__).resolve().parent.parent
DATABASES = {"default": {
    "ENGINE": "django.contrib.gis.db.backends.postgis",
    "NAME": "$DB_NAME", "USER": "$DB_USER", "PASSWORD": "$PASS",
    "HOST": "127.0.0.1", "PORT": "5432",
}}
ALLOWED_HOSTS = list(globals().get("ALLOWED_HOSTS", [])) + ["$HOST", "localhost", "127.0.0.1"]
CSRF_TRUSTED_ORIGINS = list(globals().get("CSRF_TRUSTED_ORIGINS", [])) + ["http://$HOST", "https://$HOST"]
STATIC_ROOT = _BASE / "staticfiles"
MEDIA_ROOT = _BASE / "media"
# <<< deploy.sh auto-config <<<
PYEOF

echo "-- pip install"
venv/bin/pip install -q -r requirements.txt gunicorn
[ "$MODE" = "daphne" ] && venv/bin/pip install -q daphne

if [ "$MODE" = "daphne" ]; then
  EXEC="$REMOTE_DIR/venv/bin/daphne -b 127.0.0.1 -p 8000 motoride.asgi:application"
else
  EXEC="$REMOTE_DIR/venv/bin/gunicorn motoride.wsgi:application --bind 127.0.0.1:8000 --workers 3 --timeout 60"
fi

cat > "/etc/systemd/system/$SERVICE.service" <<UNIT
[Unit]
Description=MotoTaxi Django
After=network.target postgresql.service

[Service]
User=root
WorkingDirectory=$REMOTE_DIR
ExecStart=$EXEC
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null 2>&1

echo "-- nginx"
cat > /etc/nginx/conf.d/mototaxi_ws_map.conf <<'NGX'
map $http_upgrade $connection_upgrade { default upgrade; '' close; }
NGX
cat > /etc/nginx/sites-available/mototaxi <<'NGX'
server {
    listen 80 default_server;
    server_name _;
    client_max_body_size 25M;

    location /static/ { alias __RD__/staticfiles/; }
    location /media/  { alias __RD__/media/; }

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_read_timeout 3600;
    }
}
NGX
sed -i "s|__RD__|$REMOTE_DIR|g" /etc/nginx/sites-available/mototaxi
ln -sf /etc/nginx/sites-available/mototaxi /etc/nginx/sites-enabled/mototaxi
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable nginx >/dev/null 2>&1
systemctl restart nginx

echo "-- migrate + collectstatic + restart"
venv/bin/python manage.py migrate --noinput
venv/bin/python manage.py collectstatic --noinput -v0
systemctl restart "$SERVICE"
sleep 4

if ! systemctl is-active --quiet "$SERVICE"; then
  echo "ERROR: service start nahi hui. Logs:"
  journalctl -u "$SERVICE" -n 40 --no-pager
  exit 1
fi
CODE=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/ || true)
echo "-- service: active | http check (127.0.0.1): $CODE"
journalctl -u "$SERVICE" -n 8 --no-pager
EOS
}

# ======================= REMOTE: RESTORE ==============================
restore_script() { cat <<'EOS'
set -uo pipefail
DB_NAME=$1
sudo -u postgres pg_restore --no-owner -d "$DB_NAME" /tmp/old.dump \
  || echo "   (pg_restore ne warnings diye, aam taur par theek hai)"
rm -f /tmp/old.dump
touch /root/.mototaxi_imported
EOS
}

# =============================== 1. COMPILE ===========================
echo "==> 1/6 Compile (sirf badli hui files)"
python setup.py build_ext --inplace

# ============================== 2. SSH KEY ============================
echo "==> 2/6 SSH key check"
if ! ssh $SSH_OPTS -o BatchMode=yes "$SERVER" true 2>/dev/null; then
  echo "   key nahi mili, server ka password ek baar maangega..."
  [ -f ~/.ssh/id_ed25519 ] || [ -f ~/.ssh/id_rsa ] || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
  ssh-copy-id -o StrictHostKeyChecking=accept-new "$SERVER"
fi

rsync_project() {
  rsync "$1" \
    --exclude="venv/" --exclude=".git/" --exclude=".idea/" \
    --exclude="build/" --exclude="__pycache__/" \
    --exclude="*.c" --exclude="*.pyc" --exclude="db.sqlite3" \
    --exclude="media/" --exclude="staticfiles/" \
    --exclude="driver_documents/" --exclude="vehicle_documents/" \
    --exclude="/*.so" \
    --include="*/" \
    --include="*.so" \
    --include="migrations/*.py" \
    --include="__init__.py" \
    --include="requirements.txt" \
    --include="locale/***" \
    --include="templates/***" --include="**/templates/***" \
    --include="template/***" --include="**/template/***" \
    --include="static/***" --include="**/static/***" \
    --exclude="*" \
    --no-perms --no-group --omit-dir-times \
    -e "ssh $SSH_OPTS" \
    ./ "$SERVER:$REMOTE_DIR/"
}

if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "==> DRY RUN (kuch upload nahi hoga)"
  ssh_run "mkdir -p $REMOTE_DIR" || true
  rsync_project "-avn"
  echo "Dry run khatam."
  exit 0
fi

# ============================== 3. BOOTSTRAP ==========================
echo "==> 3/6 Server setup (pehli baar 5-10 min lagte hain)"
bootstrap_script | ssh_put /tmp/mt_bootstrap.sh
ssh_run "bash /tmp/mt_bootstrap.sh '$REMOTE_DIR' '$DB_NAME' '$DB_USER' '$USE_REDIS' '${FORCE_SETUP:-0}'"

# ============================== 4. UPLOAD =============================
echo "==> 4/6 Upload"
rsync_project "-av"

# plain .py files jo filter ki wajah se nahi jaati (server par pehli baar hi jaati hain)
EXTRA=()
for f in manage.py main.py motoride/settings.py motoride/wsgi.py motoride/asgi.py; do
  [ -f "$f" ] && EXTRA+=("$f")
done
IGN="--ignore-existing"
[ "${SYNC_SETTINGS:-0}" = "1" ] && IGN=""
rsync -a $IGN --relative "${EXTRA[@]}" -e "ssh $SSH_OPTS" "$SERVER:$REMOTE_DIR/"

# ========================= 5. OLD DATA (optional) =====================
if [ -n "$OLD_SERVER" ]; then
  echo "==> 5/6 Purana data import ($OLD_SERVER)"
  if ssh_run "[ -f /root/.mototaxi_imported ]" && [ "${FORCE_IMPORT:-0}" != "1" ]; then
    echo "   pehle hi import ho chuka hai, skip (dobara: FORCE_IMPORT=1)"
  else
    OLD_OPTS="-o StrictHostKeyChecking=accept-new"
    echo "   database dump..."
    ssh $OLD_OPTS "$OLD_SERVER" "sudo -u postgres pg_dump -Fc $OLD_DB" | ssh_put /tmp/old.dump
    restore_script | ssh_put /tmp/mt_restore.sh
    ssh_run "bash /tmp/mt_restore.sh '$DB_NAME'"
    echo "   media + documents copy..."
    ssh $OLD_OPTS "$OLD_SERVER" "cd $OLD_DIR && tar cf - \$(ls -d media driver_documents vehicle_documents 2>/dev/null)" \
      | ssh $SSH_OPTS "$SERVER" "cd $REMOTE_DIR && tar xf -" || echo "   (media copy mein kuch dikkat, check karo)"
  fi
else
  echo "==> 5/6 Purana data: skip (--from OLD_SERVER se import hota hai)"
fi

# ============================== 6. FINALIZE ===========================
echo "==> 6/6 Config + migrate + static + restart"
finalize_script | ssh_put /tmp/mt_finalize.sh
ssh_run "bash /tmp/mt_finalize.sh '$REMOTE_DIR' '$SERVICE' '$DB_NAME' '$DB_USER' '$HOST' '$MODE'"

echo
echo "=========================================="
echo " DONE  ->  http://$HOST/"
echo " DB password server par: /root/.mototaxi_db_pass"
echo "=========================================="