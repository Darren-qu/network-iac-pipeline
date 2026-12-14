#!/usr/bin/env bash
# Step 3. NetBox (netbox-docker, pinned tag) on the NetBox VM.   sudo bash scripts/20-netbox.sh
# All service passwords are generated here into env/*.env (root, 0600). DB_CONN_MAX_AGE=0: with the default,
# the inventory plugin's parallel requests exhausted PostgreSQL connections in the lab ("too many clients").
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
need_root; need_ubuntu

say "Docker and git"
install_docker; install_packages git jq   # jq: scripts/21-netbox-objects.sh
ok "$(docker --version)"

D=/opt/netbox-docker
if [ ! -d "$D/.git" ]; then
  git clone -q -b "$NETBOX_DOCKER_TAG" --depth 1 https://github.com/netbox-community/netbox-docker.git "$D"
fi
ok "netbox-docker $(git -C "$D" describe --tags 2>/dev/null || echo "$NETBOX_DOCKER_TAG")"
cd "$D" || die "no $D"

say "Secrets (generated once)"
if [ ! -f .iac-secrets-set ]; then
  DB=$(gen 16); R=$(gen 16); RC=$(gen 16); SK=$(gen 32); PEP=$(gen 32)
  sed -i "s/^DB_PASSWORD=.*/DB_PASSWORD=$DB/; s/^REDIS_PASSWORD=.*/REDIS_PASSWORD=$R/; s/^REDIS_CACHE_PASSWORD=.*/REDIS_CACHE_PASSWORD=$RC/; s/^SECRET_KEY=.*/SECRET_KEY='$SK'/" env/netbox.env
  grep -q '^API_TOKEN_PEPPER_1=' env/netbox.env && sed -i "s/^API_TOKEN_PEPPER_1=.*/API_TOKEN_PEPPER_1=$PEP/" env/netbox.env \
    || echo "API_TOKEN_PEPPER_1=$PEP" >> env/netbox.env
  sed -i "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$DB/" env/postgres.env
  sed -i "s/^REDIS_PASSWORD=.*/REDIS_PASSWORD=$R/" env/redis.env
  sed -i "s/^REDIS_PASSWORD=.*/REDIS_PASSWORD=$RC/" env/redis-cache.env
  touch .iac-secrets-set
  unset DB R RC SK PEP
fi
grep -q '^DB_CONN_MAX_AGE=' env/netbox.env && sed -i 's/^DB_CONN_MAX_AGE=.*/DB_CONN_MAX_AGE=0/' env/netbox.env || echo 'DB_CONN_MAX_AGE=0' >> env/netbox.env
grep -q '^ALLOWED_HOSTS=' env/netbox.env && sed -i "s/^ALLOWED_HOSTS=.*/ALLOWED_HOSTS=$NETBOX_HOST localhost/" env/netbox.env || echo "ALLOWED_HOSTS=$NETBOX_HOST localhost" >> env/netbox.env
chmod 0600 env/*.env
ok "env/*.env: 0600, DB_CONN_MAX_AGE=0"

cat > docker-compose.override.yml <<EOF
# Written by scripts/20-netbox.sh
services:
  netbox:
    ports:
      - "$NETBOX_PORT:8080"
    restart: unless-stopped
    # The first start runs all migrations (several minutes). With the default 90 s the container is marked
    # unhealthy, the worker refuses to start, and compose fails.
    healthcheck:
      start_period: 600s
  netbox-worker:
    restart: unless-stopped
  postgres:
    restart: unless-stopped
  redis:
    restart: unless-stopped
  redis-cache:
    restart: unless-stopped
EOF

say "Start (the first start runs database migrations; up to 10 minutes)"
docker compose pull -q
docker compose up -d
wait_http "http://localhost:$NETBOX_PORT/login/" 600
ok "NetBox answers on port $NETBOX_PORT"

say "First superuser (you type the password; it is not stored anywhere else)"
# Counted in the database, not remembered in a marker file: without a terminal createsuperuser skips and still exits 0.
supers() { docker compose exec -T netbox /opt/netbox/netbox/manage.py shell -c \
  'from users.models import User; print(User.objects.filter(is_superuser=True).count())' 2>/dev/null | tail -1; }
if [ "$(supers)" -gt 0 ] 2>/dev/null; then
  ok "a superuser exists already - skipped"
else
  [ -t 0 ] || die "run this script in a terminal: createsuperuser asks for the password interactively"
  docker compose exec netbox /opt/netbox/netbox/manage.py createsuperuser
  [ "$(supers)" -gt 0 ] 2>/dev/null || die "no superuser was created"
  ok "superuser created"
fi

say "Done"
echo "   Next: scripts/21-netbox-objects.sh (tag, manufacturer, platform), then enter the pilot devices."
