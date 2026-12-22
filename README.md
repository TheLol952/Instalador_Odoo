# Instalador de Odoo con Docker

Instalador interactivo para entornos aislados de Odoo Community o Enterprise con
Docker Compose v2, PostgreSQL 15 y Odoo 19.0 por defecto. Las contraseñas no pasan
por la interpolación de Compose y pueden contener `$`, `#`, `@`, `!`, `%`, `&`,
comillas, barras invertidas, `:` y otros símbolos. Se excluyen NUL, CR y LF porque
las credenciales usadas por PostgreSQL y la configuración de Odoo son valores de
una sola línea.

## Causa raíz y solución

Compose interpola expresiones con `$` en el YAML y también procesa su archivo
`.env`; las comillas simples del YAML no desactivan esa fase. El instalador anterior
copiaba la contraseña a `.env`, `docker-compose.yml`, variables de entorno de tres
servicios y `odoo.conf`. Una secuencia como `$g` podía convertirse en una variable
vacía antes de llegar a PostgreSQL u Odoo.

La solución centraliza las credenciales en archivos locales bajo `secrets/`, con
permisos restringidos, dentro de un directorio `700`, y excluidos de Git:

- `secrets/postgres_password` es la única fuente de la contraseña de base.
  PostgreSQL la consume mediante `POSTGRES_PASSWORD_FILE`.
- Odoo y sus tareas auxiliares crean dentro del contenedor un `.pgpass` temporal.
  Sólo se escapan `:` y `\`, como exige libpq; los bytes originales no cambian.
- `secrets/odoo_master_password` se incorpora a una copia temporal y privada de
  `odoo.conf`. Odoo 18 usa `RawConfigParser`, por lo que `%` no se interpola.
- La contraseña, nombre y login del administrador inicial se montan únicamente
  durante `odoo-init` mediante `docker-compose.init.yml` y se eliminan al terminar.
- `.env` contiene exclusivamente valores no secretos y normalizados.

La imagen oficial de PostgreSQL admite de forma nativa la variante `_FILE` para
`POSTGRES_PASSWORD`. El puerto 5432 sólo se declara con `expose`; no se publica en
el host. Odoo continúa ligado exclusivamente a `127.0.0.1`.

## Requisitos y uso

- Ubuntu o Debian con `apt` y acceso a `sudo`.
- Conexión a Internet.
- Para Enterprise, acceso autorizado al repositorio privado `odoo/enterprise`.

```bash
git clone <URL-DEL-REPOSITORIO>
cd Instalador_Odoo
chmod +x OdooInstall.sh
./OdooInstall.sh
```

El instalador genera contraseñas de 288 bits cuando se deja vacío el campo. Si se
pega una contraseña externa, `read -s` y `printf '%s'` la conservan literalmente:
no se usa `eval`, `source .env` ni expansión sin comillas.

### Modos de base de datos

1. **Una sola base con inicialización.** Crea la base inicial y limita Odoo a esa base.
2. **Varias bases con inicialización.** Crea la base inicial y, si se indican,
   bases adicionales. El selector descubre automáticamente las bases de Odoo
   que se creen o restauren después en el PostgreSQL del entorno.
3. **Sin base inicial.** Arranca Odoo y PostgreSQL sin crear una base de
   aplicación. Abre `http://localhost:<puerto>/web/database/manager` y selecciona
   **Restore Database** para importar un respaldo compatible con la versión
   instalada. Usa la contraseña maestra guardada en `secrets/odoo_master_password`.

Para corregir un entorno multibase ya instalado, edita su `config/odoo.conf`,
elimina las líneas `db_name` y `dbfilter` si existen, y cambia `list_db` a
`True`. Comprueba que su `.env` tenga `ODOO_MULTI_DB=true` y aplica los cambios
con `sudo docker compose up -d --force-recreate web`.

### Permisos de los montajes

El instalador prepara los archivos en Linux antes de iniciar PostgreSQL.
En WSL conviene instalar en el sistema de archivos de Ubuntu, donde se
conservan los modos y grupos POSIX. Compose añade el grupo `HOST_CONFIG_GID`
al usuario de Odoo. Se usa el grupo primario del instalador y, si es GID 0,
se crea o reutiliza el grupo de sistema `odoo-bind`.

Los cuatro scripts montados y los directorios de módulos reciben modo `750`.
Los archivos de módulos reciben `640` o `750` si el propietario ya podía
ejecutarlos. Los montajes siguen siendo de solo lectura. La reparación omite
entradas ocultas y deja intactos `.env`, `secrets/` y `config/odoo.conf`.
Guarda las credenciales fuera de los árboles de módulos. Si detecta enlaces
o una ACL que tendría que modificar, se detiene e indica la ruta.

Después de actualizar módulos en un entorno generado con esta versión,
ejecuta desde su raíz como propietario del proyecto

```bash
./scripts/permissions.sh repair &&
  ./scripts/validate-config.sh &&
  ./scripts/permissions.sh web &&
  sudo docker compose up -d --force-recreate web
```

Para revisar los modos sin modificarlos usa `./scripts/permissions.sh check`.
La opción `web` construye la imagen y comprueba el acceso efectivo con Python
en un contenedor temporal sin dependencias. La instalación con base inicial
también ejecuta la opción `init` antes de eliminar los secretos transitorios.
Un reinicio directo con Compose omite estos controles.

El instalador también valida la configuración y las credenciales.

1. `scripts/validate-config.sh` comprueba archivos requeridos, permisos,
   valores vacíos, CR/LF/NUL, referencias heredadas y `docker compose config
   --quiet`, sin imprimir secretos. Los modos con inicialización también
   ejecutan la variante `--init` para comprobar las credenciales transitorias.
2. `credential-check` hace una conexión de sólo lectura (`SELECT 1`) con el secreto
   configurado. Si un volumen existente conserva otra contraseña, el despliegue se
   detiene. No cambia roles, contraseñas, bases ni volúmenes.

## Configurar una contraseña generada externamente

Para una instalación nueva, simplemente péguela cuando el instalador la solicite.
No agregue comillas ni duplique `$`.

Para escribir un secreto de forma automatizada o migrar un entorno generado sin
dejar el valor en el historial del shell, use una lectura silenciosa:

```bash
cd /ruta/al/entorno
umask 077
IFS= read -rsp 'Contraseña PostgreSQL actual: ' DB_SECRET; printf '\n'
printf '%s' "$DB_SECRET" > secrets/postgres_password
unset DB_SECRET
chgrp "$(id -g)" secrets/postgres_password
chmod 640 secrets/postgres_password
./scripts/validate-config.sh
```

Ese procedimiento acepta literalmente múltiples símbolos especiales. No use
`echo`, no ponga la contraseña en la línea de comandos y no agregue comillas al
archivo: las comillas serían parte de la contraseña.

En un volumen ya inicializado, el archivo debe contener la contraseña que el rol
de PostgreSQL **ya tiene**. Cambiar sólo el archivo no cambia el rol: la imagen
oficial usa `POSTGRES_PASSWORD_FILE` para inicializar un `PGDATA` vacío, pero no
reescribe credenciales en volúmenes existentes. Compruébelo así:

```bash
sudo docker compose up -d db
sudo docker compose --profile tools run --rm credential-check
```

Una falla detiene el procedimiento. No siga con `web` hasta reconciliar la
discrepancia con autorización.

## Cambio autorizado de contraseña

Una rotación requiere una operación coordinada, ventana de mantenimiento y copia
de seguridad verificada:

1. Detenga sólo el servicio `web`; no baje ni elimine el volumen.
2. Cambie la contraseña del rol dentro de PostgreSQL mediante una sesión segura
   (`\password nombre_del_rol` en `psql`). No incluya el valor en argumentos ni SQL
   guardado en el historial.
3. Escriba exactamente ese nuevo valor en `secrets/postgres_password` con el método
   anterior, grupo `HOST_CONFIG_GID` y permisos `640`.
4. Ejecute `./scripts/validate-config.sh` y luego `credential-check`.
5. Sólo si ambos pasan, recree `web` con `sudo docker compose up -d --build web`.

El instalador y los scripts nunca ejecutan esta rotación automáticamente. Si no hay
autorización para modificar el rol existente, restaure en el archivo el secreto
actual y deténgase.

## Operación cotidiana

```bash
./scripts/validate-config.sh
sudo docker compose ps
sudo docker compose logs -f web
sudo docker compose restart web
```

Los volúmenes se llaman `<entorno>-db-data` y `<entorno>-web-data`. Mantenga el
mismo `COMPOSE_PROJECT_NAME`. Nunca use `docker compose down -v` salvo que exista
una decisión explícita de destruir el entorno.

`odoo-init` está en el perfil `init` y en un override separado. No participa en
reinicios normales. Sus secretos transitorios se borran después de la instalación;
para volver a ejecutarlo se deben crear de nuevo explícitamente.

Para Nginx u otro proxy inverso, el backend sigue siendo local y puede utilizar:

```nginx
client_max_body_size 100m;
```

## Pruebas

La prueba crea sólo archivos temporales y credenciales ficticias. Verifica la
conversión reversible a `.pgpass`, la master password, la ausencia de secretos en
el render de Compose y que no aparezca la advertencia de variables no definidas:

```bash
tests/test-special-passwords.sh
```

También puede inspeccionarse la configuración sin revelar valores:

```bash
./scripts/validate-config.sh
sudo docker compose --profile tools run --rm credential-check
```

Ninguna de estas validaciones elimina bases, reinicializa PostgreSQL, modifica
credenciales ni publica PostgreSQL en Internet.
