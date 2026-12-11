# TLS híbrido en MCP-ASIR

## Cloudflare y el origen

El origen de producción del MCP y de la landing exige TLS 1.3 con
`X25519MLKEM768`. Este grupo combina X25519 y ML-KEM-768 al establecer las
claves de sesión. Cloudflare valida el certificado y el nombre del origen
con una regla Full (strict) para los dos servicios. En el borde público la
negociación sigue dependiendo del cliente. El certificado del origen usa
ECDSA y OAuth mantiene sus mecanismos de firma.

[Caddyfile de ejemplo](../deploy/Caddyfile.landing) y
[regla de Cloudflare](../deploy/cloudflare/asir-origin-strict.json) usan
dominios reservados para documentación. Sustituye los nombres por los de tu
despliegue. Verifica primero que tu versión de Caddy admite el grupo y que
Cloudflare puede acceder a ambos servicios antes de exigirlo en producción.
Guarda la configuración anterior para poder restaurarla si falla la comprobación.

Desde el host del origen, prueba con un OpenSSL compatible. La primera
conexión debe indicar `X25519MLKEM768` y verificación correcta. La segunda
debe fallar durante la negociación.

```bash
origin=mcp.example.org
for group in X25519MLKEM768 X25519; do
  openssl s_client -connect 127.0.0.1:443 -servername "$origin" \
    -verify_hostname "$origin" -verify_return_error -tls1_3 \
    -groups "$group" -brief </dev/null
done
```

La sonda local verifica la política del origen. En el corte de MCP-ASIR
también se observó el grupo en el ServerHello de una conexión iniciada por
Cloudflare y se comprobó el funcionamiento del MCP desde el dominio público.

## HTTPS hacia el corpus

El MCP y el sincronizador usan el pooler PostgreSQL en el despliegue actual.
La ruta opcional por la Data API de Supabase requiere TLS 1.3 con
`X25519MLKEM768` hasta la entrada HTTPS del proveedor. Allí termina la conexión
que controla el cliente. Las pruebas sintéticas cubren paridad con PostgreSQL,
roles separados, aplicación de deltas y rechazo de TLS clásico. El corte y
la medición posterior de un delta sobre el corpus real siguen pendientes.

1. Prepara la base del corpus y el esquema de [versionado](rag-versioning.md).
   Crea dos identidades técnicas de Supabase Auth en el proyecto del corpus,
   una lectora y otra escritora. Adapta los UUID de
   [install.sql](../deploy/corpus-api/install.sql) y ejecútalo como el
   propietario de los objetos de `asir`, con permiso para crear roles. La
   Data API expone `public`. Mantén privados los esquemas `asir` y `asir_api`.
2. Guarda un JSON por identidad fuera de Git y con modo `0600`. Usa
   `project_ref` (20 caracteres), `purpose` (`reader` o `writer`),
   `publishable_key`, `email` y `password`. El cliente deriva el dominio
   `<project_ref>.supabase.co` del fichero y valida su certificado. Usa la clave
   publicable del proyecto y las credenciales de la identidad correspondiente.
3. Para el MCP, establece `ASIR_BACKEND=https` y
   `ASIR_CORPUS_API_CONFIG` con la ruta del JSON lector. En Docker, la ruta
   debe quedar dentro del montaje de configuración. Para el sincronizador,
   pasa `--corpus-api-config` con el JSON escritor. Ambos entornos necesitan
   `curl` con soporte de `X25519MLKEM768`. Para volver al pooler, restaura
   `ASIR_BACKEND=postgres` y retira el argumento del sincronizador.
4. Antes del corte, compara consultas y referencias, mide el tiempo real de
   los checks y publica un delta controlado con un solo escritor. Si la
   respuesta de una publicación se pierde, resuelve el identificador de
   operación antes de cambiar de ruta o reintentar.

Para reproducir el ensayo con PostgreSQL, pgvector y PostgREST aislados,
ejecuta `RAG_TEST_PYTHON=.venv/bin/python tests/rag/run-corpus-api.sh` desde
la raíz. La CI también comprueba desde la imagen MCP que el cliente rechaza
un servidor limitado a `X25519`.
