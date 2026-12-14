#!/usr/bin/env bash
# Step 2. Gitea with PostgreSQL in Docker, on the Gitea VM.   sudo bash scripts/10-gitea.sh
# Registration closed, sign-in required to see anything, Actions on, mail through the company relay.
# The database password is generated here and kept in /opt/gitea/.env (root, 0600), never in the compose file.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root; need_ubuntu

say "Docker"
install_docker; ok "$(docker --version)"

D=/opt/gitea
install -d -m 0755 "$D" "$D/data" "$D/postgres"
if [ ! -f "$D/.env" ]; then
  umask 077
  printf 'POSTGRES_PASSWORD=%s\n' "$(gen 24)" > "$D/.env"
  umask 022
fi
chmod 0600 "$D/.env"; chown root:root "$D/.env"

TLS_ENV=""
if [ -n "${GITEA_TLS_CERT:-}" ]; then
  [ -f "$GITEA_TLS_CERT" ] && [ -f "$GITEA_TLS_KEY" ] || die "GITEA_TLS_CERT / GITEA_TLS_KEY not found"
  install -d -m 0750 -o 1000 -g 1000 "$D/data/certs"
  install -m 0640 -o 1000 -g 1000 "$GITEA_TLS_CERT" "$D/data/certs/cert.pem"
  install -m 0640 -o 1000 -g 1000 "$GITEA_TLS_KEY" "$D/data/certs/key.pem"
  TLS_ENV="      - GITEA__server__PROTOCOL=https
      - GITEA__server__CERT_FILE=/data/certs/cert.pem
      - GITEA__server__KEY_FILE=/data/certs/key.pem"
fi

say "Compose file (no secrets in it)"
cat > "$D/docker-compose.yml" <<EOF
# Written by scripts/10-gitea.sh. The database password comes from .env (root only).
services:
  db:
    image: $POSTGRES_IMAGE
    restart: always
    environment:
      - POSTGRES_USER=gitea
      - POSTGRES_DB=gitea
      - POSTGRES_PASSWORD=\${POSTGRES_PASSWORD}
    volumes:
      - ./postgres:/var/lib/postgresql/data

  server:
    image: $GITEA_IMAGE
    container_name: gitea
    restart: always
    depends_on: [db]
    environment:
      - USER_UID=1000
      - USER_GID=1000
      - GITEA__database__DB_TYPE=postgres
      - GITEA__database__HOST=db:5432
      - GITEA__database__NAME=gitea
      - GITEA__database__USER=gitea
      - GITEA__database__PASSWD=\${POSTGRES_PASSWORD}
      - GITEA__server__DOMAIN=$GITEA_HOST
      - GITEA__server__SSH_DOMAIN=$GITEA_HOST
      - GITEA__server__ROOT_URL=$GITEA_URL/
      - GITEA__server__SSH_PORT=$GITEA_SSH_PORT
      - GITEA__security__INSTALL_LOCK=true
      - GITEA__service__DISABLE_REGISTRATION=true
      - GITEA__service__REQUIRE_SIGNIN_VIEW=true
      - GITEA__actions__ENABLED=true
      - GITEA__actions__DEFAULT_ACTIONS_URL=$ACTIONS_URL
      - GITEA__mailer__ENABLED=true
      - GITEA__mailer__PROTOCOL=smtp
      - GITEA__mailer__SMTP_ADDR=$SMTP_HOST
      - GITEA__mailer__SMTP_PORT=$SMTP_PORT
      - GITEA__mailer__FROM=$ALERT_FROM
$TLS_ENV
    ports:
      - "$GITEA_HTTP_PORT:3000"
      - "$GITEA_SSH_PORT:22"
    volumes:
      - ./data:/data
      - /etc/timezone:/etc/timezone:ro
      - /etc/localtime:/etc/localtime:ro
EOF
chmod 0644 "$D/docker-compose.yml"

say "Start"
(cd "$D" && docker compose up -d --quiet-pull)
wait_http "$GITEA_URL/api/healthz" 300
ok "Gitea answers at $GITEA_URL"

say "First administrator"
if docker exec -u git gitea gitea admin user list --admin 2>/dev/null | awk 'NR>1' | grep -q .; then
  ok "an administrator exists already - skipped"
else
  read -rp "   administrator user name [netops-admin]: " admin; admin=${admin:-netops-admin}
  read -rp "   administrator e-mail: " email
  # A random first password, printed once on this terminal only; Gitea forces a change at first sign-in.
  docker exec -u git gitea gitea admin user create --admin --username "$admin" --email "$email" \
    --random-password --must-change-password
fi

say "Gitea's SSH host key - note it, the runner setup asks you to compare"
docker exec gitea sh -c 'for f in /data/ssh/ssh_host_ed25519_key.pub /data/ssh/ssh_host_ecdsa_key.pub; do [ -f "$f" ] && ssh-keygen -lf "$f"; done' || true

say "Done"
echo "   Sign in at $GITEA_URL, change the password, and turn on 2FA for the administrator."
echo "   Next: scripts/20-netbox.sh on the NetBox VM."
