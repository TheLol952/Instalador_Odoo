#!/usr/bin/env bash
set -euo pipefail

echo "==== Instalador de Odoo único por entorno Docker + Compose v2 ===="

need_cmd() {
  command -v "$1" >/dev/null 2>&1
}

sudo_keep_alive() {
  sudo -v
  while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
}

slugify() {
  echo "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

dbify() {
  echo "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/_/g; s/^_+//; s/_+$//'
}

random_password() {
  if need_cmd openssl; then
    # 288 bits; base64 puede incluir +, / y =. No se filtran símbolos.
    openssl rand -base64 36 | tr -d '\n'
  else
    date +%s%N | sha256sum | cut -d' ' -f1
  fi
}

write_secret() {
  local destination="$1"
  local value="$2"

  if [ -z "$value" ]; then
    echo "No se puede guardar un secreto vacío."
    exit 1
  fi
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    echo "Las contraseñas no pueden contener saltos de línea (LF/CR)."
    exit 1
  fi

  (umask 077; printf '%s' "$value" > "$destination")
  # El directorio secrets/ es 700. El grupo permite que el UID no-root de
  # Odoo lo lea mediante group_add aun cuando Compose use un bind mount.
  chgrp "$HOST_CONFIG_GID" "$destination"
  chmod 640 "$destination"
}

port_in_use() {
  local port="$1"

  if need_cmd ss; then
    ss -ltn | awk '{print $4}' | grep -Eq "[:.]${port}$"
  else
    return 1
  fi
}

validate_port() {
  local port="$1"

  if ! [[ "$port" =~ ^[0-9]+$ ]]; then
    echo "Puerto inválido"
    exit 1
  fi

  if ((port < 1024 || port > 65535)); then
    echo "Puerto fuera de rango"
    exit 1
  fi

  if port_in_use "$port"; then
    echo "El puerto ${port} ya está ocupado. Selecciona otro puerto para Odoo."
    exit 1
  fi
}

next_free_port() {
  local port="$1"

  while port_in_use "$port"; do
    port=$((port + 1))
  done

  echo "$port"
}

if ! need_cmd apt-get; then
  echo "Este instalador está pensado para Ubuntu/Debian con apt."
  exit 1
fi

sudo_keep_alive

# ------------------------
# Carpeta raíz del instalador
# ------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo ""
read -rp "Nombre de la carpeta del entorno, ej: venecia-odoo-enterprise: " PROJECT_FOLDER_NAME

if [ -z "$PROJECT_FOLDER_NAME" ]; then
  echo "Debes ingresar un nombre de carpeta."
  exit 1
fi

PROJECT_FOLDER_NAME="$(slugify "$PROJECT_FOLDER_NAME")"
PROJECT_ROOT="${SCRIPT_DIR}/${PROJECT_FOLDER_NAME}"

echo ""
echo ">> El entorno se instalará en:"
echo "   ${PROJECT_ROOT}"
echo ""

mkdir -p "${PROJECT_ROOT}"
cd "${PROJECT_ROOT}"

# ------------------------
# Dependencias base
# ------------------------
echo ">> Instalando dependencias base..."
sudo apt-get update -y
sudo apt-get install -y ca-certificates curl gnupg lsb-release git openssl iproute2 python3

# ------------------------
# Preguntas al usuario
# ------------------------
read -rp "¿Qué versión de Odoo querés instalar? [19.0]: " ODOO_VERSION
ODOO_VERSION="${ODOO_VERSION:-19.0}"
if ! [[ "$ODOO_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "Versión de Odoo inválida. Usa el formato 18.0, 19.0, etc."
  exit 1
fi

echo ""
echo "Selecciona edición:"
echo "  1) Community"
echo "  2) Enterprise"
read -rp "Opción [1/2] [1]: " EDITION
EDITION="${EDITION:-1}"

case "$EDITION" in
  1) EDITION_NAME="community" ;;
  2) EDITION_NAME="enterprise" ;;
  *) echo "Opción inválida: $EDITION"; exit 1 ;;
esac

echo ""
read -rp "Nombre único interno del entorno para Docker [${PROJECT_FOLDER_NAME}]: " PROJECT_SLUG
PROJECT_SLUG="${PROJECT_SLUG:-$PROJECT_FOLDER_NAME}"
PROJECT_SLUG="$(slugify "$PROJECT_SLUG")"

echo ""
echo "¿Cómo quieres instalar Odoo?"
echo "  1) Una sola base con inicialización"
echo "  2) Varias bases con inicialización"
echo "  3) Sin base inicial (para restaurar o migrar)"
read -rp "Opción [1/2/3] [1]: " DATABASE_OPTION
ODOO_MULTI_DB=false
ODOO_DB_NAME=""
ODOO_DB_NAMES=""
case "${DATABASE_OPTION:-1}" in
  1) ;;
  2|3) ODOO_MULTI_DB=true ;;
  *) echo "Opción inválida: $DATABASE_OPTION"; exit 1 ;;
esac

if [ "$DATABASE_OPTION" != "3" ]; then
  DEFAULT_DB_NAME="$(dbify "$PROJECT_SLUG")"
  read -rp "Nombre de la base de datos inicial [${DEFAULT_DB_NAME}]: " ODOO_DB_NAME
  ODOO_DB_NAME="$(dbify "${ODOO_DB_NAME:-$DEFAULT_DB_NAME}")"
  if [ -z "$ODOO_DB_NAME" ] || [ "$ODOO_DB_NAME" = postgres ] ||
     [ "$ODOO_DB_NAME" = template0 ] || [ "$ODOO_DB_NAME" = template1 ]; then
    echo "Nombre de base de datos inválido o reservado."
    exit 1
  fi
  ODOO_DB_NAMES="$ODOO_DB_NAME"
fi

DEFAULT_DB_USER="odoo_$(dbify "$PROJECT_SLUG")"
read -rp "Usuario PostgreSQL/Odoo DB [${DEFAULT_DB_USER}]: " ODOO_DB_USER
ODOO_DB_USER="${ODOO_DB_USER:-$DEFAULT_DB_USER}"
ODOO_DB_USER="$(dbify "$ODOO_DB_USER")"

echo ""
read -rsp "Contraseña PostgreSQL/Odoo DB [auto-generar]: " ODOO_DB_PASSWORD
echo ""
if [ -z "$ODOO_DB_PASSWORD" ]; then
  ODOO_DB_PASSWORD="$(random_password)"
fi

DEFAULT_ODOO_PORT="$(next_free_port 8069)"
read -rp "Puerto local para publicar Odoo detrás de Nginx [${DEFAULT_ODOO_PORT}]: " ODOO_HOST_PORT
ODOO_HOST_PORT="${ODOO_HOST_PORT:-$DEFAULT_ODOO_PORT}"
validate_port "$ODOO_HOST_PORT"

if [ -n "$ODOO_DB_NAME" ]; then
  read -rp "Nombre del primer usuario administrador [Administrador]: " ODOO_ADMIN_NAME
  ODOO_ADMIN_NAME="${ODOO_ADMIN_NAME:-Administrador}"

  read -rp "Usuario/correo del primer usuario administrador [admin]: " ODOO_ADMIN_LOGIN
  ODOO_ADMIN_LOGIN="${ODOO_ADMIN_LOGIN:-admin}"

  while true; do
    read -rsp "Contraseña inicial del administrador de Odoo (obligatoria): " ODOO_ADMIN_PASSWORD
    echo ""
    if [ -n "$ODOO_ADMIN_PASSWORD" ]; then
      break
    fi
    echo "La contraseña no puede quedar vacía; no se mostrará ni se conservará después de inicializar."
  done
fi

read -rsp "Master password interna de Odoo [auto-generar]: " ODOO_MASTER_PASSWORD
echo ""
if [ -z "$ODOO_MASTER_PASSWORD" ]; then
  ODOO_MASTER_PASSWORD="$(random_password)"
fi

if [ "$DATABASE_OPTION" = "2" ]; then
  echo ""
  read -rp "Bases adicionales para inicializar ahora, separadas por comas [ninguna]: " INITIAL_DATABASES_INPUT
  IFS=',' read -ra REQUESTED_DATABASES <<< "$INITIAL_DATABASES_INPUT"
  declare -a INITIAL_DATABASES=("$ODOO_DB_NAME")
  for REQUESTED_DATABASE in "${REQUESTED_DATABASES[@]}"; do
    NORMALIZED_DATABASE="$(dbify "$REQUESTED_DATABASE")"
    if [ -z "$NORMALIZED_DATABASE" ] || [ "$NORMALIZED_DATABASE" = postgres ] ||
       [ "$NORMALIZED_DATABASE" = template0 ] || [ "$NORMALIZED_DATABASE" = template1 ]; then
      echo "La lista contiene un nombre de base inválido o reservado."
      exit 1
    fi

    DATABASE_ALREADY_LISTED="false"
    for EXISTING_DATABASE in "${INITIAL_DATABASES[@]}"; do
      if [ "$NORMALIZED_DATABASE" = "$EXISTING_DATABASE" ]; then
        DATABASE_ALREADY_LISTED="true"
        break
      fi
    done
    if [ "$DATABASE_ALREADY_LISTED" = "false" ]; then
      INITIAL_DATABASES+=("$NORMALIZED_DATABASE")
    fi
  done

  ODOO_DB_NAMES="$(IFS=,; echo "${INITIAL_DATABASES[*]}")"
fi

# ------------------------
# Instalar Docker + Compose v2
# ------------------------
echo ""
echo ">> Instalando/actualizando Docker repo oficial + Compose v2..."

sudo install -m 0755 -d /etc/apt/keyrings

. /etc/os-release

if [ "${ID}" != "ubuntu" ] && [ "${ID}" != "debian" ]; then
  echo "Sistema detectado: ${ID}. Este script solo soporta Ubuntu/Debian."
  exit 1
fi

DOCKER_GPG="/etc/apt/keyrings/docker.gpg"

if [ ! -f "$DOCKER_GPG" ]; then
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" | sudo gpg --dearmor -o "$DOCKER_GPG"
  sudo chmod a+r "$DOCKER_GPG"
fi

ARCH="$(dpkg --print-architecture)"
CODENAME="${VERSION_CODENAME:-$(lsb_release -cs)}"

echo "deb [arch=${ARCH} signed-by=${DOCKER_GPG}] https://download.docker.com/linux/${ID} ${CODENAME} stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

sudo apt-get update -y
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

echo ""
echo ">> Versiones instaladas:"
docker --version || true
docker compose version || true

echo ""
echo ">> Verificando que Docker esté iniciado..."

if ! sudo docker info >/dev/null 2>&1; then
  echo "   Docker no está activo. Intentando iniciar Docker..."

  if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl start docker || true
    sudo systemctl enable docker || true
  fi

  if ! sudo docker info >/dev/null 2>&1; then
    sudo service docker start || true
  fi
fi

if ! sudo docker info >/dev/null 2>&1; then
  echo ""
  echo "❌ Docker está instalado, pero el daemon no está corriendo."
  echo ""
  echo "Si estás en WSL, abre Docker Desktop en Windows y activa:"
  echo "Settings > Resources > WSL Integration > Ubuntu-24.04"
  echo ""
  echo "Luego vuelve a ejecutar:"
  echo "Ejecuta nuevamente el instalador."
  exit 1
fi

echo "   Docker está activo."

# ------------------------
# Crear estructura del proyecto
# ------------------------
echo ""
echo ">> Creando estructura en:"
echo "   ${PROJECT_ROOT}"

umask 077
HOST_CONFIG_GID="$(id -g)"
if [ "$HOST_CONFIG_GID" = 0 ]; then
  groupadd --system --force odoo-bind
  HOST_CONFIG_GID="$(getent group odoo-bind | cut -d: -f3)"
  [[ "$HOST_CONFIG_GID" =~ ^[1-9][0-9]*$ ]] || exit 1
fi
mkdir -p config scripts enterprise secrets
chmod 700 secrets

# ------------------------
# Clonar Odoo Core
# ------------------------
if [ ! -d "${PROJECT_ROOT}/odoo/.git" ]; then
  echo ">> Clonando Odoo Core rama ${ODOO_VERSION}..."
  git clone https://github.com/odoo/odoo.git -b "${ODOO_VERSION}" --depth=1 odoo
else
  echo "   - Ya existe ./odoo, omitiendo clone."
fi

# ------------------------
# Clonar Enterprise si aplica
# ------------------------
if [ "$EDITION" = "2" ]; then
  echo ""
  echo ">> Enterprise seleccionado."
  read -rp "GitHub user con acceso a odoo/enterprise: " GITHUB_USER
  read -rsp "GitHub token, no se mostrará: " GITHUB_TOKEN
  echo ""

  if [ -z "${GITHUB_USER}" ] || [ -z "${GITHUB_TOKEN}" ]; then
    echo "Faltan credenciales para clonar Enterprise."
    exit 1
  fi

  if [ ! -d "${PROJECT_ROOT}/enterprise/.git" ]; then
    echo ">> Clonando Odoo Enterprise rama ${ODOO_VERSION}..."
    rm -rf enterprise

    # GIT_ASKPASS evita colocar el token en la URL, argv, remote o salida.
    GIT_TOKEN_FILE="${PROJECT_ROOT}/secrets/.github_token"
    GIT_ASKPASS_FILE="${PROJECT_ROOT}/scripts/.git-askpass.sh"
    write_secret "$GIT_TOKEN_FILE" "$GITHUB_TOKEN"
    unset GITHUB_TOKEN
    cat > "$GIT_ASKPASS_FILE" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  *Username*) printf '%s\n' "$GIT_AUTH_USER" ;;
  *Password*) IFS= read -r token < "$GIT_AUTH_TOKEN_FILE" || true; printf '%s\n' "$token"; unset token ;;
  *) exit 1 ;;
esac
EOF
    chmod 700 "$GIT_ASKPASS_FILE"

    if ! GIT_AUTH_USER="$GITHUB_USER" \
      GIT_AUTH_TOKEN_FILE="$GIT_TOKEN_FILE" \
      GIT_ASKPASS="$GIT_ASKPASS_FILE" \
      GIT_TERMINAL_PROMPT=0 \
      git clone -b "${ODOO_VERSION}" --depth=1 \
        "https://github.com/odoo/enterprise.git" enterprise; then
      rm -f -- "$GIT_TOKEN_FILE" "$GIT_ASKPASS_FILE"
      echo "No fue posible clonar Enterprise con las credenciales proporcionadas."
      exit 1
    fi
    rm -f -- "$GIT_TOKEN_FILE" "$GIT_ASKPASS_FILE"

  else
    echo "   - Ya existe ./enterprise, omitiendo clone."
  fi
else
  echo ">> Community seleccionado. La carpeta enterprise queda vacía."
fi

# ------------------------
# Archivo .env (sólo configuración no secreta)
# ------------------------
echo ""
echo ">> Creando .env..."

cat > .env <<EOF
COMPOSE_PROJECT_NAME=${PROJECT_SLUG}
PROJECT_SLUG=${PROJECT_SLUG}
ODOO_VERSION=${ODOO_VERSION}
ODOO_DB_NAME=${ODOO_DB_NAME}
ODOO_DB_USER=${ODOO_DB_USER}
ODOO_HOST_PORT=${ODOO_HOST_PORT}
ODOO_MULTI_DB=${ODOO_MULTI_DB}
ODOO_DB_NAMES=${ODOO_DB_NAMES}
ODOO_MEMORY_LIMIT=1g
ODOO_MEMORY_RESERVATION=400m
ODOO_CPU_LIMIT=1.50
ODOO_PIDS_LIMIT=300
HOST_CONFIG_GID=$HOST_CONFIG_GID
ODOO_EDITION=$EDITION_NAME
EOF

chmod 600 .env

write_secret secrets/postgres_password "$ODOO_DB_PASSWORD"
write_secret secrets/odoo_master_password "$ODOO_MASTER_PASSWORD"
if [ -n "$ODOO_DB_NAME" ]; then
  write_secret secrets/odoo_admin_name "$ODOO_ADMIN_NAME"
  write_secret secrets/odoo_admin_login "$ODOO_ADMIN_LOGIN"
  write_secret secrets/odoo_admin_password "$ODOO_ADMIN_PASSWORD"
fi
unset ODOO_DB_PASSWORD ODOO_MASTER_PASSWORD ODOO_ADMIN_PASSWORD

# Las credenciales del administrador solo existen durante la inicialización.
# Se purgan incluso si una etapa posterior termina con error.
remove_admin_credentials() {
  local secret_file
  for secret_file in odoo_admin_password odoo_admin_name odoo_admin_login; do
    if [ -f "${PROJECT_ROOT}/secrets/${secret_file}" ]; then
      # El archivo ya está excluido de Git; se elimina sin imprimir su contenido.
      rm -f -- "${PROJECT_ROOT}/secrets/${secret_file}"
    fi
  done
}
trap remove_admin_credentials EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------
# Dockerfile actualizado
# ------------------------
echo ">> Creando Dockerfile..."

cat > Dockerfile <<EOF
FROM odoo:${ODOO_VERSION}

USER root

RUN apt-get update && apt-get install -y \\
        python3-pip \\
        unrar-free \\
        libarchive-tools \\
        sed \\
    && pip install --break-system-packages \\
        PyJWT \\
        cryptography \\
        xmltodict \\
        rarfile \\
        py7zr \\
        jsonschema \\
        psycopg2-binary \\
    && apt-get clean \\
    && rm -rf /var/lib/apt/lists/*

# Limitar las solicitudes HTTP a 100 MB. Nginx debe usar client_max_body_size 100m.
RUN sed -i -E \
        's/^[[:space:]]*DEFAULT_MAX_CONTENT_LENGTH[[:space:]]*=.*/DEFAULT_MAX_CONTENT_LENGTH = 100 * 1024 * 1024/' \
        /usr/lib/python3/dist-packages/odoo/http.py \
    && python3 -m py_compile /usr/lib/python3/dist-packages/odoo/http.py

USER odoo
EOF

# ------------------------
# Configuración de Odoo
# ------------------------
echo ">> Creando config/odoo.conf..."

cat > config/odoo.conf <<EOF
[options]
db_host = db
db_port = 5432
db_user = ${ODOO_DB_USER}
EOF

if [ "$ODOO_MULTI_DB" = "false" ]; then
  cat >> config/odoo.conf <<EOF
db_name = ${ODOO_DB_NAME}
dbfilter = ^${ODOO_DB_NAME}$
list_db = False
EOF
else
  cat >> config/odoo.conf <<EOF
list_db = True
EOF
fi

cat >> config/odoo.conf <<EOF

addons_path = /usr/lib/python3/dist-packages/odoo/addons,/mnt/enterprise-addons,/mnt/custom-addons
data_dir = /var/lib/odoo

http_interface = 0.0.0.0
http_port = 8069

proxy_mode = True
without_demo = all

limit_time_cpu = 600
limit_time_real = 1200
limit_time_real_cron = 1200
max_cron_threads = 1
log_level = info
EOF

chgrp "$HOST_CONFIG_GID" config/odoo.conf
chmod 640 config/odoo.conf

# ------------------------
# Adaptador de secretos para Odoo/libpq
# ------------------------
echo ">> Creando scripts/prepare-odoo-runtime.sh..."

cat > scripts/prepare-odoo-runtime.sh <<'EOF'
#!/usr/bin/env bash
# Este archivo se debe cargar con "source" para conservar PGPASSFILE.
set -euo pipefail

read_secret() {
  local path="$1"
  local label="$2"
  local lines

  if [ ! -f "$path" ] || [ ! -s "$path" ]; then
    echo "Secreto requerido ausente o vacío: ${label}." >&2
    return 1
  fi
  lines="$(awk 'END { print NR }' "$path")"
  if [ "$lines" -ne 1 ]; then
    echo "El secreto ${label} debe ocupar exactamente una línea." >&2
    return 1
  fi
  if ! cmp -s "$path" <(LC_ALL=C tr -d '\000\r\n' < "$path"); then
    echo "El secreto ${label} contiene NUL o saltos de línea no admitidos." >&2
    return 1
  fi

  IFS= read -r SECRET_VALUE < "$path" || true
  if [ -z "$SECRET_VALUE" ]; then
    echo "El secreto ${label} está vacío." >&2
    return 1
  fi
}

umask 077
RUNTIME_CONFIG="${ODOO_RUNTIME_CONFIG_PATH:-/tmp/odoo-runtime.conf}"
RUNTIME_PGPASS="${ODOO_RUNTIME_PGPASS_PATH:-/tmp/odoo.pgpass}"
BASE_CONFIG="${ODOO_BASE_CONFIG:-/etc/odoo/odoo.conf}"
MASTER_SECRET="${ODOO_MASTER_PASSWORD_FILE:-/run/secrets/odoo_master_password}"
DB_SECRET="${POSTGRES_PASSWORD_FILE:-/run/secrets/postgres_password}"

cp "$BASE_CONFIG" "$RUNTIME_CONFIG"
read_secret "$MASTER_SECRET" odoo_master_password
printf '\nadmin_passwd = %s\n' "$SECRET_VALUE" >> "$RUNTIME_CONFIG"

read_secret "$DB_SECRET" postgres_password
PGPASS_PASSWORD="${SECRET_VALUE//\\/\\\\}"
PGPASS_PASSWORD="${PGPASS_PASSWORD//:/\\:}"
printf 'db:5432:*:%s:%s\n' "$ODOO_DB_USER" "$PGPASS_PASSWORD" > "$RUNTIME_PGPASS"
chmod 600 "$RUNTIME_CONFIG" "$RUNTIME_PGPASS"

export PGPASSFILE="$RUNTIME_PGPASS"
export ODOO_RUNTIME_CONFIG="$RUNTIME_CONFIG"
unset SECRET_VALUE PGPASS_PASSWORD
EOF

chgrp "$HOST_CONFIG_GID" scripts/prepare-odoo-runtime.sh
chmod 750 scripts/prepare-odoo-runtime.sh

echo ">> Creando scripts/start-odoo.sh..."

cat > scripts/start-odoo.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /usr/local/bin/prepare-odoo-runtime.sh

COMMAND=(odoo -c "$ODOO_RUNTIME_CONFIG")
if [ "${ODOO_MULTI_DB:-false}" = "false" ]; then
  COMMAND+=(-d "$ODOO_DB_NAME")
fi
exec "${COMMAND[@]}"
EOF

chgrp "$HOST_CONFIG_GID" scripts/start-odoo.sh
chmod 750 scripts/start-odoo.sh

# ------------------------
# Script inicializador de DB Odoo
# ------------------------
echo ">> Creando scripts/init-odoo-db.sh..."

cat > scripts/init-odoo-db.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /usr/local/bin/prepare-odoo-runtime.sh
IFS=',' read -ra DATABASE_NAMES <<< "$ODOO_DB_NAMES"

for ADMIN_SECRET in odoo_admin_name odoo_admin_login odoo_admin_password; do
  read_secret "/run/secrets/${ADMIN_SECRET}" "$ADMIN_SECRET"
done

for DATABASE_NAME in "${DATABASE_NAMES[@]}"; do
  echo ">> Verificando si la base Odoo '${DATABASE_NAME}' ya está inicializada..."

  if ODOO_DB_NAME="$DATABASE_NAME" python3 <<'PY'
import os
import sys
import psycopg2

try:
    conn = psycopg2.connect(
        host=os.environ["HOST"],
        dbname=os.environ["ODOO_DB_NAME"],
        user=os.environ["ODOO_DB_USER"],
    )
    cur = conn.cursor()
    cur.execute("""
        SELECT EXISTS (
            SELECT 1
              FROM ir_module_module
             WHERE name = 'base'
               AND state = 'installed'
        )
    """)
    initialized = cur.fetchone()[0]
    cur.close()
    conn.close()
    sys.exit(0 if initialized else 1)
except Exception:
    sys.exit(1)
PY
  then
    echo ">> La base '${DATABASE_NAME}' ya está inicializada. No se reinstala."
    continue
  fi

  echo ">> Inicializando base Odoo '${DATABASE_NAME}' con módulo base..."

  odoo -c "$ODOO_RUNTIME_CONFIG" \
    -d "${DATABASE_NAME}" \
    -i base \
    --without-demo=all \
    --stop-after-init

  echo ">> Configurando el administrador de '${DATABASE_NAME}'..."

  odoo shell -c "$ODOO_RUNTIME_CONFIG" -d "${DATABASE_NAME}" <<'PY'
from pathlib import Path

admin = env.ref('base.user_admin', raise_if_not_found=False)

if not admin:
    raise RuntimeError("No se encontró el usuario administrador base de Odoo")

admin_name = Path('/run/secrets/odoo_admin_name').read_text()
admin_login = Path('/run/secrets/odoo_admin_login').read_text()
admin_password = Path('/run/secrets/odoo_admin_password').read_text()
admin.write({
    'name': admin_name,
    'login': admin_login,
    'email': admin_login,
    'password': admin_password,
})
env.cr.commit()
PY
done

echo ">> Bases permitidas inicializadas correctamente."
EOF

chgrp "$HOST_CONFIG_GID" scripts/init-odoo-db.sh
chmod 750 scripts/init-odoo-db.sh

# ------------------------
# Prevalidación y comprobación de credenciales existentes
# ------------------------
echo ">> Creando validaciones previas..."

cat > scripts/check-db-credentials.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

SECRET_PATH="${POSTGRES_PASSWORD_FILE:-/run/secrets/postgres_password}"
if [ ! -s "$SECRET_PATH" ]; then
  echo "ERROR: el secreto PostgreSQL está ausente o vacío." >&2
  exit 1
fi
if [ "$(awk 'END { print NR }' "$SECRET_PATH")" -ne 1 ] || \
   ! cmp -s "$SECRET_PATH" <(LC_ALL=C tr -d '\000\r\n' < "$SECRET_PATH"); then
  echo "ERROR: el secreto PostgreSQL debe ser una sola línea sin NUL/CR/LF." >&2
  exit 1
fi

IFS= read -r DB_PASSWORD < "$SECRET_PATH" || true
ESCAPED_PASSWORD="${DB_PASSWORD//\\/\\\\}"
ESCAPED_PASSWORD="${ESCAPED_PASSWORD//:/\\:}"
umask 077
printf '%s:5432:%s:%s:%s\n' \
  "$PGHOST" "$PGDATABASE" "$PGUSER" "$ESCAPED_PASSWORD" > /tmp/credential-check.pgpass
unset DB_PASSWORD ESCAPED_PASSWORD
export PGPASSFILE=/tmp/credential-check.pgpass

if ! psql --no-password --set=ON_ERROR_STOP=1 --tuples-only --no-align \
  --command='SELECT 1' >/dev/null 2>/tmp/credential-check.err; then
  echo "ERROR: PostgreSQL está activo, pero rechazó las credenciales configuradas." >&2
  echo "El volumen puede haber sido inicializado con otra contraseña; no se modificó nada." >&2
  echo "Verifica el secreto o realiza una rotación autorizada antes de continuar." >&2
  exit 1
fi

echo "Credenciales PostgreSQL verificadas sin mostrar el secreto."
EOF

chgrp "$HOST_CONFIG_GID" scripts/check-db-credentials.sh
chmod 750 scripts/check-db-credentials.sh

cat > scripts/bind-permissions.py <<'EOF'
import os
import stat
import sys
from pathlib import Path

action, gid_text, edition = sys.argv[1:]
gid = int(gid_text)
probe = action in ("web", "init")
if action not in ("repair", "check", "web", "init"):
    sys.exit("Acción de permisos desconocida")


def fail(path, reason):
    sys.exit(f"ERROR de permisos en {path}: {reason}. Grupo esperado {gid}. "
             "Revise propietario, ACL y montaje. Ejecute scripts/permissions.sh repair como propietario.")


def inspect(path, directory=False, script=False):
    info = path.lstat()
    if directory:
        if not stat.S_ISDIR(info.st_mode):
            fail(path, "se requiere un directorio real")
    elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        fail(path, "se requiere un archivo regular sin enlaces")
    if probe:
        if not os.access(path, os.R_OK | (os.X_OK if directory or script else 0)):
            fail(path, f"acceso denegado a UID {os.geteuid()}, grupos {os.getgroups()}")
        return
    mode = stat.S_IMODE(info.st_mode)
    expected = 0o750 if directory or script or mode & 0o100 else 0o640
    if action == "repair":
        if info.st_gid != gid or mode != expected:
            if "system.posix_acl_access" in os.listxattr(path):
                fail(path, "ACL personalizada, ajuste manual necesario")
            if info.st_gid != gid:
                os.chown(path, -1, gid, follow_symlinks=False)
            path.chmod(expected)
            info = path.lstat()
            mode = stat.S_IMODE(info.st_mode)
    if info.st_gid != gid or mode != expected:
        fail(path, f"modo {mode:o}, GID {info.st_gid}, se requiere modo {expected:o}")


def walk(path):
    inspect(path, directory=True)
    with os.scandir(path) as entries:
        for entry in entries:
            if entry.name.startswith("."):
                continue
            if entry.is_dir(follow_symlinks=False):
                walk(Path(entry.path))
            else:
                inspect(Path(entry.path))


try:
    if probe:
        if os.geteuid() == 0 or gid not in [os.getegid(), *os.getgroups()]:
            fail("Odoo", f"UID {os.geteuid()} o grupos incorrectos")
        scripts = Path("/usr/local/bin")
        names = ["prepare-odoo-runtime", "start-odoo" if action == "web" else "init-odoo-db"]
        enterprise, custom = Path("/mnt/enterprise-addons"), Path("/mnt/custom-addons")
        secrets = ["postgres_password", "odoo_master_password"]
        if action == "init":
            secrets.extend(["odoo_admin_name", "odoo_admin_login", "odoo_admin_password"])
        for path in ["/etc/odoo/odoo.conf", *("/run/secrets/" + s for s in secrets)]:
            if not os.access(path, os.R_OK):
                fail(path, "sin lectura")
    else:
        for parent in ("odoo", "scripts"):
            if Path(parent).is_symlink():
                fail(parent, "enlace simbólico")
        scripts = Path("scripts")
        names = ["prepare-odoo-runtime", "start-odoo", "init-odoo-db", "check-db-credentials"]
        enterprise, custom = Path("enterprise"), Path("odoo/addons")
    for name in names:
        inspect(scripts / (name + ".sh"), script=True)
    walk(enterprise)
    walk(custom)
    if edition == "enterprise":
        inspect(enterprise / "web_enterprise/__manifest__.py")
except OSError as exc:
    fail(exc.filename, exc.strerror)
EOF

cat > scripts/permissions.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
gid="$(sed -n 's/^HOST_CONFIG_GID=//p' .env)"
edition="$(sed -n 's/^ODOO_EDITION=//p' .env)"
[[ "$gid" =~ ^[0-9]+$ ]] || { echo "HOST_CONFIG_GID inválido" >&2; exit 1; }
case "${1:-check}" in
  repair|check) python3 -I scripts/bind-permissions.py "${1:-check}" "$gid" "$edition" ;;
  web|init)
    files=(-f docker-compose.yml)
    service=web
    if [ "$1" = init ]; then
      files+=(-f docker-compose.init.yml --profile init)
      service=odoo-init
    fi
    sudo docker compose --env-file .env "${files[@]}" run --rm -T --no-deps --build \
      --entrypoint python3 "$service" -I - "$1" "$gid" "$edition" < scripts/bind-permissions.py
    ;;
  *) echo "Uso: $0 [repair|check|web|init]" >&2; exit 2 ;;
esac
EOF
chmod 700 scripts/permissions.sh

cat > scripts/validate-config.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"
CHECK_INIT=false
if [ "${1:-}" = "--init" ]; then
  CHECK_INIT=true
elif [ "$#" -ne 0 ]; then
  echo "Uso: $0 [--init]" >&2
  exit 2
fi

fail() { echo "ERROR: $*" >&2; exit 1; }
check_secret() {
  local path="$1"
  local label="$2"
  local mode
  [ -s "$path" ] || fail "falta el secreto no vacío ${label}."
  [ "$(awk 'END { print NR }' "$path")" -eq 1 ] || \
    fail "${label} debe ocupar exactamente una línea."
  cmp -s "$path" <(LC_ALL=C tr -d '\000\r\n' < "$path") || \
    fail "${label} contiene NUL o saltos de línea."
  mode="$(stat -c '%a' "$path")"
  [ "$mode" = 640 ] || fail "${label} debe tener permisos 640 (actual: ${mode})."
  [ "$(stat -c '%g' "$path")" = "$EXPECTED_SECRET_GID" ] || \
    fail "${label} no pertenece al grupo HOST_CONFIG_GID."
}

[ -f .env ] || fail "no existe .env."
for key in COMPOSE_PROJECT_NAME PROJECT_SLUG ODOO_VERSION \
  ODOO_DB_USER ODOO_HOST_PORT HOST_CONFIG_GID; do
  grep -Eq "^${key}=.+$" .env || fail "${key} falta o está vacío en .env."
done
grep -Eq '^ODOO_MULTI_DB=(true|false)$' .env || fail "ODOO_MULTI_DB debe ser true o false."
for key in ODOO_DB_NAME ODOO_DB_NAMES; do
  grep -q "^${key}=" .env || fail "${key} falta en .env."
  if [ "$CHECK_INIT" = true ] || grep -qx 'ODOO_MULTI_DB=false' .env; then
    grep -Eq "^${key}=.+$" .env || fail "${key} está vacío en .env."
  fi
done
EXPECTED_SECRET_GID="$(sed -n 's/^HOST_CONFIG_GID=//p' .env)"
[[ "$EXPECTED_SECRET_GID" =~ ^[0-9]+$ ]] || fail "HOST_CONFIG_GID no es numérico."
if grep -Eq '^(ODOO_DB_PASSWORD|POSTGRES_PASSWORD|ODOO_MASTER_PASSWORD|ODOO_ADMIN_PASSWORD)=' .env; then
  fail ".env contiene una contraseña heredada; migra el valor a secrets/."
fi

check_secret secrets/postgres_password postgres_password
check_secret secrets/odoo_master_password odoo_master_password

COMPOSE_FILES=(-f docker-compose.yml)
if [ "$CHECK_INIT" = true ]; then
  for secret in odoo_admin_name odoo_admin_login odoo_admin_password; do
    check_secret "secrets/${secret}" "$secret"
  done
  COMPOSE_FILES+=(-f docker-compose.init.yml)
fi

if grep -Eq '\$\{(ODOO_DB_PASSWORD|POSTGRES_PASSWORD|ODOO_MASTER_PASSWORD|ODOO_ADMIN_PASSWORD)' \
  docker-compose.yml docker-compose.init.yml; then
  fail "Compose intenta interpolar una contraseña."
fi
./scripts/permissions.sh check
docker compose --env-file .env "${COMPOSE_FILES[@]}" config --quiet
echo "Configuración validada; ningún secreto fue mostrado."
EOF

chmod 700 scripts/validate-config.sh

# ------------------------
# docker-compose.yml
# ------------------------
echo ">> Creando docker-compose.yml..."

cat > docker-compose.yml <<'EOF'
services:
  db:
    image: postgres:15
    container_name: "${PROJECT_SLUG}-db"
    restart: unless-stopped
    environment:
      POSTGRES_DB: "${ODOO_DB_NAME:-postgres}"
      POSTGRES_USER: "${ODOO_DB_USER}"
      POSTGRES_PASSWORD_FILE: /run/secrets/postgres_password
    secrets:
      - postgres_password
    volumes:
      - db-data:/var/lib/postgresql/data
    expose:
      - "5432"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U \"$${POSTGRES_USER}\" -d \"$${POSTGRES_DB}\""]
      interval: 10s
      timeout: 5s
      retries: 10
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "5"

  credential-check:
    image: postgres:15
    group_add:
      - "${HOST_CONFIG_GID}"
    profiles: ["tools"]
    restart: "no"
    depends_on:
      db:
        condition: service_healthy
    security_opt:
      - no-new-privileges:true
    secrets:
      - postgres_password
    volumes:
      - ./scripts/check-db-credentials.sh:/usr/local/bin/check-db-credentials.sh:ro
    environment:
      PGHOST: db
      PGDATABASE: "${ODOO_DB_NAME:-postgres}"
      PGUSER: "${ODOO_DB_USER}"
    command: ["bash", "/usr/local/bin/check-db-credentials.sh"]

  web:
    build: .
    container_name: "${PROJECT_SLUG}-web"
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
    ports:
      - "127.0.0.1:${ODOO_HOST_PORT}:8069"
    group_add:
      - "${HOST_CONFIG_GID}"
    security_opt:
      - no-new-privileges:true
    secrets:
      - postgres_password
      - odoo_master_password
    pids_limit: ${ODOO_PIDS_LIMIT}
    mem_limit: "${ODOO_MEMORY_LIMIT}"
    mem_reservation: "${ODOO_MEMORY_RESERVATION}"
    cpus: "${ODOO_CPU_LIMIT}"
    volumes:
      - web-data:/var/lib/odoo
      - ./config/odoo.conf:/etc/odoo/odoo.conf:ro
      - ./enterprise:/mnt/enterprise-addons:ro
      - ./odoo/addons:/mnt/custom-addons:ro
      - ./scripts/prepare-odoo-runtime.sh:/usr/local/bin/prepare-odoo-runtime.sh:ro
      - ./scripts/start-odoo.sh:/usr/local/bin/start-odoo.sh:ro
    environment:
      ODOO_DB_USER: "${ODOO_DB_USER}"
      ODOO_DB_NAME: "${ODOO_DB_NAME}"
      ODOO_MULTI_DB: "${ODOO_MULTI_DB}"
    command: ["bash", "/usr/local/bin/start-odoo.sh"]
    healthcheck:
      test:
        - CMD-SHELL
        - >
          python3 -c "import urllib.request;
          urllib.request.urlopen(
          'http://127.0.0.1:8069/web/login',
          timeout=5)"
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 60s
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "5"

volumes:
  db-data:
    name: "${PROJECT_SLUG}-db-data"
  web-data:
    name: "${PROJECT_SLUG}-web-data"

secrets:
  postgres_password:
    file: ./secrets/postgres_password
  odoo_master_password:
    file: ./secrets/odoo_master_password
EOF

echo ">> Creando docker-compose.init.yml..."

cat > docker-compose.init.yml <<'EOF'
services:
  odoo-init:
    build: .
    container_name: "${PROJECT_SLUG}-init"
    profiles: ["init"]
    restart: "no"
    depends_on:
      db:
        condition: service_healthy
    group_add:
      - "${HOST_CONFIG_GID}"
    security_opt:
      - no-new-privileges:true
    secrets:
      - postgres_password
      - odoo_master_password
      - odoo_admin_name
      - odoo_admin_login
      - odoo_admin_password
    volumes:
      - web-data:/var/lib/odoo
      - ./config/odoo.conf:/etc/odoo/odoo.conf:ro
      - ./enterprise:/mnt/enterprise-addons:ro
      - ./odoo/addons:/mnt/custom-addons:ro
      - ./scripts/prepare-odoo-runtime.sh:/usr/local/bin/prepare-odoo-runtime.sh:ro
      - ./scripts/init-odoo-db.sh:/usr/local/bin/init-odoo-db.sh:ro
    environment:
      HOST: db
      ODOO_DB_USER: "${ODOO_DB_USER}"
      ODOO_DB_NAME: "${ODOO_DB_NAME}"
      ODOO_DB_NAMES: "${ODOO_DB_NAMES}"
    command: ["bash", "/usr/local/bin/init-odoo-db.sh"]
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "5"

secrets:
  odoo_admin_name:
    file: ./secrets/odoo_admin_name
  odoo_admin_login:
    file: ./secrets/odoo_admin_login
  odoo_admin_password:
    file: ./secrets/odoo_admin_password
EOF

# ------------------------
# Levantar entorno
# ------------------------
echo ""
echo ">> Levantando servicios..."

validate_port "$ODOO_HOST_PORT"
./scripts/permissions.sh repair
if [ -n "$ODOO_DB_NAME" ]; then
  ./scripts/validate-config.sh --init
  ./scripts/permissions.sh init
else
  ./scripts/validate-config.sh
fi
./scripts/permissions.sh web
sudo docker compose -f docker-compose.yml up -d db
sudo docker compose -f docker-compose.yml --profile tools run --rm credential-check
if [ -n "$ODOO_DB_NAME" ]; then
  sudo docker compose --env-file .env -f docker-compose.yml -f docker-compose.init.yml \
    --profile init run --rm odoo-init
  remove_admin_credentials
  ./scripts/validate-config.sh
fi
validate_port "$ODOO_HOST_PORT"
sudo docker compose -f docker-compose.yml up -d web

echo ""
echo "✅ Listo."
echo "   Entorno: ${PROJECT_SLUG}"
echo "   Carpeta: ${PROJECT_ROOT}"
echo "   Odoo:    http://localhost:${ODOO_HOST_PORT}"
echo "   Bases inicializadas: ${ODOO_DB_NAMES:-ninguna}"
if [ "$ODOO_MULTI_DB" = "true" ]; then
  echo "   Gestor de bases: http://localhost:${ODOO_HOST_PORT}/web/database/manager"
  echo "   Archivo de la contraseña maestra: secrets/odoo_master_password"
fi
if [ -n "$ODOO_DB_NAME" ]; then
  echo ""
  echo " ADMINISTRADOR INICIAL DE ODOO"
  printf 'Nombre:     %s\n' "$ODOO_ADMIN_NAME"
  printf 'Usuario:    %s\n' "$ODOO_ADMIN_LOGIN"
  echo "La contraseña es la que ingresaste y no se muestra ni se conserva."
fi

echo ""
echo "Las contraseñas persistentes permanecen protegidas en secrets/."
echo ""
echo "Comandos útiles:"
echo "   cd ${PROJECT_ROOT}"
echo "   sudo docker compose ps"
echo "   sudo docker compose logs -f web"
echo "   sudo docker compose restart web"
echo "   sudo docker compose restart"
echo ""
