#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${REPO_ROOT}/OdooInstall.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEST_DIR"' EXIT

extract_heredoc() {
  local marker="$1"
  local destination="$2"
  awk -v marker="$marker" '
    $0 == marker { copying = 1; next }
    copying && $0 == "EOF" { exit }
    copying { print }
  ' "$INSTALLER" > "$destination"
  [ -s "$destination" ] || { echo "No se pudo extraer: ${marker}" >&2; exit 1; }
  chmod +x "$destination"
}

FAKE_DB_PASSWORD="$(printf '%s\n' 'A$g#@!%&"'"'"'\\path:colon;=+[]{}() $(literal) `literal`')"
FAKE_MASTER_PASSWORD="$(printf '%s\n' 'M$z#@!%&"'"'"'\\master:;=+[]{}()')"

mkdir -p "$TEST_DIR/runtime" "$TEST_DIR/compose/secrets" "$TEST_DIR/compose/scripts" \
  "$TEST_DIR/compose/config" "$TEST_DIR/compose/enterprise" "$TEST_DIR/compose/odoo/addons"
printf '%s' "$FAKE_DB_PASSWORD" > "$TEST_DIR/runtime/postgres_password"
printf '%s' "$FAKE_MASTER_PASSWORD" > "$TEST_DIR/runtime/odoo_master_password"
printf '%s\n' '[options]' 'db_host = db' 'db_user = test_user' > "$TEST_DIR/runtime/odoo.conf"
chmod 600 "$TEST_DIR/runtime/postgres_password" "$TEST_DIR/runtime/odoo_master_password"

extract_heredoc "cat > scripts/prepare-odoo-runtime.sh <<'EOF'" \
  "$TEST_DIR/runtime/prepare-odoo-runtime.sh"

ODOO_DB_USER=test_user \
ODOO_BASE_CONFIG="$TEST_DIR/runtime/odoo.conf" \
ODOO_MASTER_PASSWORD_FILE="$TEST_DIR/runtime/odoo_master_password" \
POSTGRES_PASSWORD_FILE="$TEST_DIR/runtime/postgres_password" \
ODOO_RUNTIME_CONFIG_PATH="$TEST_DIR/runtime/generated.conf" \
ODOO_RUNTIME_PGPASS_PATH="$TEST_DIR/runtime/generated.pgpass" \
  bash -c 'source "$1"' _ "$TEST_DIR/runtime/prepare-odoo-runtime.sh"

python3 - "$TEST_DIR/runtime/postgres_password" "$TEST_DIR/runtime/odoo_master_password" \
  "$TEST_DIR/runtime/generated.pgpass" "$TEST_DIR/runtime/generated.conf" <<'PY'
from pathlib import Path
import sys

db_secret, master_secret, pgpass_path, config_path = map(Path, sys.argv[1:])

def split_pgpass(line: str):
    fields, current, escaped = [], [], False
    for char in line:
        if escaped:
            current.append(char)
            escaped = False
        elif char == "\\":
            escaped = True
        elif char == ":":
            fields.append("".join(current))
            current = []
        else:
            current.append(char)
    fields.append("".join(current))
    return fields

db_expected = db_secret.read_text()
master_expected = master_secret.read_text()
fields = split_pgpass(pgpass_path.read_text().rstrip("\n"))
assert len(fields) == 5
assert fields == ["db", "5432", "*", "test_user", db_expected]

config = config_path.read_text()
assert config.endswith(f"\nadmin_passwd = {master_expected}\n")
assert db_expected not in config
PY

# Comprueba que los YAML generados no reciben secretos por interpolación.
extract_heredoc "cat > docker-compose.yml <<'EOF'" "$TEST_DIR/compose/docker-compose.yml"
extract_heredoc "cat > docker-compose.init.yml <<'EOF'" "$TEST_DIR/compose/docker-compose.init.yml"
if grep -Eq '\$\{(ODOO_DB_PASSWORD|POSTGRES_PASSWORD|ODOO_MASTER_PASSWORD|ODOO_ADMIN_PASSWORD)' \
  "$TEST_DIR/compose/docker-compose.yml" "$TEST_DIR/compose/docker-compose.init.yml"; then
  echo "Compose todavía interpola una contraseña." >&2
  exit 1
fi

printf '%s' "$FAKE_DB_PASSWORD" > "$TEST_DIR/compose/secrets/postgres_password"
printf '%s' "$FAKE_MASTER_PASSWORD" > "$TEST_DIR/compose/secrets/odoo_master_password"
printf '%s' 'Administrador ficticio' > "$TEST_DIR/compose/secrets/odoo_admin_name"
printf '%s' 'admin@example.invalid' > "$TEST_DIR/compose/secrets/odoo_admin_login"
printf '%s' "$FAKE_DB_PASSWORD" > "$TEST_DIR/compose/secrets/odoo_admin_password"
chgrp "$(id -g)" "$TEST_DIR/compose/secrets/"*
chmod 640 "$TEST_DIR/compose/secrets/"*
printf '%s\n' \
  "COMPOSE_PROJECT_NAME=special-password-test-$$-$RANDOM" \
  "PROJECT_SLUG=special-password-test-$$-$RANDOM" \
  'ODOO_VERSION=18.0' \
  'ODOO_DB_NAME=test_db' \
  'ODOO_DB_USER=test_user' \
  'ODOO_HOST_PORT=18069' \
  'ODOO_MULTI_DB=false' \
  'ODOO_DB_NAMES=test_db' \
  'ODOO_MEMORY_LIMIT=1g' \
  'ODOO_MEMORY_RESERVATION=400m' \
  'ODOO_CPU_LIMIT=1.0' \
  'ODOO_PIDS_LIMIT=100' > "$TEST_DIR/compose/.env"
printf 'HOST_CONFIG_GID=%s\n' "$(id -g)" >> "$TEST_DIR/compose/.env"
printf '%s\n' 'FROM odoo:18.0' > "$TEST_DIR/compose/Dockerfile"
printf '%s\n' '[options]' > "$TEST_DIR/compose/config/odoo.conf"
chmod 640 "$TEST_DIR/compose/config/odoo.conf"

for file in bind-permissions.py permissions.sh prepare-odoo-runtime.sh start-odoo.sh \
  init-odoo-db.sh check-db-credentials.sh; do
  extract_heredoc "cat > scripts/$file <<'EOF'" "$TEST_DIR/compose/scripts/$file"
done
(
  cd "$TEST_DIR/compose"
  umask 077
  echo ODOO_EDITION=enterprise >> .env
  mkdir -p enterprise/{.git,web_enterprise} "odoo/addons/mod uno"
  touch enterprise/.git/config enterprise/web_enterprise/__manifest__.py "odoo/addons/mod uno/test.py"
  chmod 700 enterprise odoo/addons
  chmod 750 scripts/prepare-odoo-runtime.sh
  chmod 600 scripts/start-odoo.sh
  if ./scripts/permissions.sh check > error.log 2>&1; then exit 1; fi
  grep -q start-odoo.sh error.log
  ./scripts/permissions.sh repair
  ./scripts/permissions.sh repair
  ./scripts/permissions.sh check
  for path in scripts/start-odoo.sh enterprise enterprise/web_enterprise "odoo/addons/mod uno"; do
    test "$(stat -c %a "$path")" = 750
  done
  test "$(stat -c %a enterprise/web_enterprise/__manifest__.py)" = 640
  test "$(stat -c %a "odoo/addons/mod uno/test.py")" = 640
  test "$(stat -c %a enterprise/.git/config)" = 600
  ln -s ../secrets/postgres_password enterprise/link
  if ./scripts/permissions.sh repair > error.log 2>&1; then exit 1; fi
  grep -q enterprise/link error.log
  unlink enterprise/link
  test "$(stat -c %a secrets/postgres_password)" = 640
  if [ -n "${TEST_ODOO_IMAGE:-}" ]; then
    printf 'services:\n  web:\n    image: %s\n  odoo-init:\n    image: %s\n' \
      "$TEST_ODOO_IMAGE" "$TEST_ODOO_IMAGE" > test.yml
    for action in web init; do
      service=web
      if [ "$action" = init ]; then service=odoo-init; fi
      docker compose -f docker-compose.yml -f docker-compose.init.yml -f test.yml \
        --profile init run --pull never --rm -T --no-deps --entrypoint python3 \
        "$service" -I - "$action" "$(id -g)" enterprise < scripts/bind-permissions.py
    done
    docker compose -f docker-compose.yml -f docker-compose.init.yml -f test.yml \
      --profile init down -v
  fi
)

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  extract_heredoc "cat > scripts/validate-config.sh <<'EOF'" \
    "$TEST_DIR/compose/scripts/validate-config.sh"
  (
    cd "$TEST_DIR/compose"
    ./scripts/validate-config.sh --init > validation.log
    : > secrets/postgres_password
    if ./scripts/validate-config.sh --init > empty-validation.log 2>&1; then
      echo "La validación aceptó incorrectamente un secreto vacío." >&2
      exit 1
    fi
    printf '%s' "$FAKE_DB_PASSWORD" > secrets/postgres_password
    chmod 640 secrets/postgres_password
    docker compose --env-file .env -f docker-compose.yml -f docker-compose.init.yml \
      config > rendered-compose.yml 2> compose-stderr.log
    ! grep -Fq "$FAKE_DB_PASSWORD" rendered-compose.yml
    ! grep -Fq "$FAKE_MASTER_PASSWORD" rendered-compose.yml
    ! grep -Fq 'variable is not set' compose-stderr.log
  )
else
  echo "AVISO: Docker Compose no está disponible; se omitió sólo la prueba de renderizado."
fi

echo "OK: contraseñas ficticias conservadas exactamente y fuera de la interpolación de Compose."
