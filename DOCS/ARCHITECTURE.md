# ARCHITECTURE.md - Wash Points

Diseño técnico derivado de [`OVERVIEW.md`](../OVERVIEW.md). Este documento operacionaliza el SDD: define stack, modelo de datos y los mecanismos concretos que sostienen las reglas de negocio RB-1, RB-2 y RB-3 de [`AGENTS.md`](../AGENTS.md) §1.

Agente responsable: `architect` (§2.1 de AGENTS.md). Este documento **no introduce reglas de negocio**: donde `OVERVIEW.md` es ambiguo, la ambigüedad queda registrada como pregunta abierta (§10), no resuelta por decisión técnica.

---

## 1. Contexto y alcance

Wash Points centraliza la reserva de turnos en lavaderos de autos. Dos perfiles:

- **Cliente (conductor)**: busca lavaderos por proximidad en mapa, ve disponibilidad en tiempo real, reserva un turno, paga una seña obligatoria y recibe un comprobante digital QR/texto.
- **Administrador (dueño)**: configura puestos de lavado, ve la agenda, registra demanda espontánea, valida el arribo contra el comprobante y consulta métricas de capacidad instalada e ingresos diarios.

Fuera de alcance de este documento: el diseño visual de las pantallas Flutter. El proveedor de mapas quedó decidido en el slice-16 (§7.4) y la política de reembolso en el slice-14 (§10.1).

Documentos de apoyo: el índice de slices está en [`SPECS/README.md`](../SPECS/README.md) y los diagramas de contexto, contenedores, secuencias y despliegue en [`DOCS/DIAGRAMAS.md`](./DIAGRAMAS.md) (D1–D8).

## 2. Stack tecnológico (decidido)

| Capa | Tecnología | Nota |
|------|-----------|------|
| Backend | ASP.NET Core Web API (C#) | Monolito modular. Un único proceso desplegado. |
| ORM / acceso a datos | EF Core + Npgsql | Sobre PostgreSQL 16+. |
| Base de datos | PostgreSQL | Requiere extensión `btree_gist`. |
| Tiempo real | SignalR (Hub + grupos por lavadero) | Sobre el mismo proceso HTTP. |
| Pagos | Mercado Pago SDK .NET | `MercadoPagoConfig`, `PreferenceClient`, `WebhookSignatureValidator`. |
| Frontend | Flutter (Android + iOS) | Un solo cliente, con login de administrador (§7.1). |
| Mapas | **MapTiler** (teselas + geocodificación) | `GeocodificadorMapTiler` detrás del puerto `IGeocodificador`; teselas con key pública restringida en el build (§7.4). |
| Despliegue | Docker / docker-compose | Servicios `api` y `postgres` para desarrollo y despliegue (D7 en [`DIAGRAMAS.md`](./DIAGRAMAS.md)). |

Contexto del sistema: D1; contenedores: D2. Ambos en [`DOCS/DIAGRAMAS.md`](./DIAGRAMAS.md).

### 2.1 Estructura del backend

```
src/
  WashPoints.Api/              # composition root: controllers, DI, SignalR Hub, webhook MP
  WashPoints.Domain/           # entidades, máquina de estados de Turno, puertos (interfaces)
  WashPoints.Application/      # casos de uso
  WashPoints.Infrastructure/   # EF Core + Npgsql, SDK MP, implementación de puertos, outbox
tests/
  WashPoints.UnitTests/        # máquina de estados: caminos felices y de rechazo
  WashPoints.IntegrationTests/ # Testcontainers + Postgres real
```

Regla de dependencia: `Api → Application → Domain`. `Infrastructure` implementa los puertos declarados en `Domain` y no expone tipos propios hacia arriba.

### 2.2 Fronteras de módulo dentro del monolito

Seis módulos lógicos. **Ningún módulo lee tablas de otro módulo**: toda la ocupación pasa por `OcupacionService` (§4.2), que es el mecanismo que protege RB-2.

| Módulo | Responsabilidad | No hace |
|--------|------------------|---------|
| `Catalogo` | Lavaderos, puestos, tipos de lavado, precios | No toca turnos |
| `Turnos` | Máquina de estados de `Turno`, agenda, reservas | No invoca pagos |
| `Ocupacion` | Única puerta de entrada para reservar o liberar un intervalo | No decide estados de negocio |
| `Pagos` | Preferencia MP, webhook, idempotencia, conciliación | No crea turnos por su cuenta |
| `Comprobantes` | Emisión y canje de tokens | No decide quién asiste |
| `Metricas` | Lecturas agregadas para BI | No escribe en el modelo operativo |

Dependencias permitidas: `Turnos → Ocupacion`, `Pagos → Turnos` (notifica transición, no la decide), `Comprobantes → Turnos`, `Metricas → {Turnos, Pagos}` (solo lectura).

**Contrato de lectura de `Metricas` (slice-06, decidido).** `Metricas` agrega sobre el esquema existente (`turnos`, `pagos`, `puestos`, `tipos_lavado`) con consultas de **solo lectura**: no cambia estados, no escribe filas ni encola en `outbox`. Informa **tres magnitudes independientes** —señas cobradas, facturado total y facturado de mostrador— que **nunca se suman** entre sí: la seña es un adelanto y el facturado, el valor del servicio entregado (CU-09, US-A08 CA-8.2). El día se calcula en la zona local del lavadero (`America/Argentina/Buenos_Aires`, §10.6) y el alcance es siempre el `lavaderoId` del token verificado contra el `{id}` de ruta (§7.1): un administrador no puede leer métricas de otro lavadero.

Tanto la reserva como la **demanda espontánea** (`RegistrarDemandaEspontanea`) escriben la disponibilidad por la **misma** puerta `IOcupacionRepositorio` (una sola tabla `turnos`) y encolan el evento de ocupación en `outbox` **dentro de la misma transacción** de base de datos. Esa puerta única + outbox transaccional es el mecanismo concreto que protege RB-2 (§6, §7.3).

## 3. Alternativas de modelo de datos evaluadas

Se evaluaron tres modelos para representar la ocupación de un puesto de lavado. Los tres resuelven RB-1, RB-2 y RB-3; difieren en dónde vive la garantía de no-overbooking y en el costo operativo.

### 3.1 Alternativa A — Ocupación por intervalos con `EXCLUDE USING GIST` (ELEGIDA)

El turno ocupa un rango horario semiabierto `[inicio, fin)` sobre un puesto concreto. La no-solapación la impone el motor de base de datos mediante una restricción de exclusión GiST.

**RB-1.** El turno nace en `pendiente_pago` con un TTL corto (`expira_en`). Mientras está **vigente**, **bloquea** el intervalo: forma parte del predicado del `EXCLUDE` (decisión de producto de slice-01, supera a slice-00, ver §10.8). Solo un webhook de pago verificado lo mueve a `confirmado`; si el TTL vence sin pago, el worker lo lleva a `expirado`, que sale del predicado y libera el puesto. No existe "confirmado sin pago" porque esa transición no está habilitada.

**RB-2.** Reservas (`origen='app'`) y demanda espontánea (`origen='espontanea'`) escriben la **misma tabla `turnos`**. La disponibilidad es una consulta a esa tabla: no hay dos rutas de escritura que puedan divergir.

**RB-3.** El comprobante es un token de alta entropía. Se guarda su **hash SHA-256** (búsqueda, unicidad y canje) y una **copia cifrada simétrica** (AES-GCM, clave en configuración) que permite volver a mostrárselo al cliente sin exponer el claro en reposo; expira y es de un solo uso. El panel del administrador cachea los hashes del día para validar sin red y reconcilia al reconectar (el servidor es la autoridad). Ver §4.1 y §4.2.

**Costo.** Exige discipline sobre las duraciones declaradas en `tipos_lavado`. A cambio, ninguna cantidad de concurrencia ni ningún bug de aplicación puede producir un overbooking: la garantía está en el motor.

### 3.2 Alternativa B — Slots discretos con unicidad en base de datos

El administrador precalcula una grilla de `slots(puesto_id, inicio, fin)`. Reservar es insertar una fila en `ocupaciones(slot_id UNIQUE, turno_id, origen)`. La colisión la resuelve `UNIQUE`.

- **RB-1:** la fila en `ocupaciones` solo nace tras webhook verificado, igual que A.
- **RB-2:** unicidad impuesta por la BD; ambas vías de entrada comparten la tabla.
- **RB-3:** idéntico a A.

**Ventaja.** La más simple de testear y de razonar: el test de concurrencia es literalmente "insertar dos veces el mismo slot, exactamente uno gana", y la grilla es editable visualmente por el administrador.

**Por qué se descartó.** Supone duración fija por tipo de lavado. Con duraciones heterogéneas (30 y 90 minutos) la grilla combinatoria crece y hay que regenerarla y mantenerla, moviendo la complejidad del motor de BD a la aplicación.

### 3.3 Alternativa C — Log de eventos con proyección de disponibilidad

Tabla append-only `eventos_dominio` (`turno_creado`, `turno_confirmado`, `turno_cancelado`, `ocupacion_espontanea`, `turno_validado`) más una proyección desnormalizada `disponibilidad` recalculada desde el log.

- **RB-1:** la máquina de estados vive en el agregador del log; una transición inválida falla al reconstruir.
- **RB-2:** cobertura total de auditoría y BI directo sobre el log.
- **RB-3:** el canje es un evento, auditable.

**Por qué se descartó.** La proyección es eventualmente consistente: existe una ventana en que el log y la disponibilidad dicen cosas distintas. Eso roza la exigencia de RB-2 de "sin sincronización divergente" y obliga a un reconciliador permanente. Es un costo operativo alto para un MVP autoalojado de un solo proceso, y compra auditabilidad que todavía no se pidió.

### 3.4 Decisión

**Alternativa A**, con la disciplina de prueba de B: el test de concurrencia se escribe igual en los dos casos ("dos reservas simultáneas al mismo puesto y rango, exactamente una gana"), porque lo que importa es el invariante, no el mecanismo. A da la garantía en el motor de base de datos; C queda documentada por si más adelante aparece un requisito de auditoría que la justifique.

## 4. Modelo de datos

### 4.1 Esquema

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- MÍNIMO PARA RESOLVER LAS FK DE ESTE SLICE. El catálogo quedó ampliado por
-- los slices 10 y 17; ver §10.7 (cerrada para lo que bloqueaba un caso de uso).
CREATE TABLE lavaderos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre text NOT NULL,
  activo boolean NOT NULL DEFAULT true,
  -- Ubicación (slice-07, D-08.1). Nullable: un lavadero sin coordenadas no
  -- aparece en la búsqueda por proximidad, pero sigue visible para agenda y
  -- métricas. El par latitud/longitud va completo o no va.
  direccion text NULL,
  latitud   double precision NULL CHECK (latitud IS NULL OR latitud BETWEEN -90 AND 90),
  longitud  double precision NULL CHECK (longitud IS NULL OR longitud BETWEEN -180 AND 180),
  CONSTRAINT ck_lavaderos_ubicacion_completa CHECK ((latitud IS NULL) = (longitud IS NULL))
);

-- Búsqueda por proximidad (§7.4): Haversine en SQL directo, sin PostGIS.
CREATE INDEX ix_lavaderos_ubicacion
  ON lavaderos (latitud, longitud) WHERE latitud IS NOT NULL;

CREATE TABLE puestos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lavadero_id uuid NOT NULL,
  nombre text NOT NULL,
  activo boolean NOT NULL DEFAULT true
);

CREATE TABLE clientes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre text NOT NULL
);

-- Nota: la implementación actual (migración slice-00) materializa `estado`
-- como varchar(32) con un convertidor snake_case en EF Core, no como enum PG.
-- Agregar `expirado` por tanto NO requiere ALTER TYPE (SPECS/slice-01 §3).
CREATE TYPE turno_estado AS ENUM (
  'pendiente_pago',   -- creado, sin pagar aún. BLOQUEA mientras expira_en es futuro.
  'confirmado',       -- seña aprobada. OCUPA puesto.
  'en_curso',         -- cliente atendido. OCUPA puesto.
  'finalizado',       -- turno cerrado. NO ocupa.
  'cancelado',        -- cancelado por el cliente o por el admin. NO ocupa.
  'no_presentado',    -- no arribó dentro de la ventana. NO ocupa.
  'expirado'          -- venció el TTL del pendiente_pago sin confirmar. NO ocupa (slice-01).
);

CREATE TYPE turno_origen AS ENUM ('app', 'espontanea');

CREATE TABLE tipos_lavado (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lavadero_id uuid NOT NULL,
  nombre text NOT NULL,
  duracion_minutos integer NOT NULL CHECK (duracion_minutos > 0),
  precio_total numeric(10,2) NOT NULL CHECK (precio_total >= 0),
  precio_sena numeric(10,2) NOT NULL CHECK (precio_sena >= 0),
  activo boolean NOT NULL DEFAULT true
);

-- Horarios de atención semanales (slice-17, D-17.1). Franjas en hora local del
-- lavadero, 1 = lunes … 7 = domingo. Sin filas = cerrado: no existe el 24/7
-- implícito. La baja es lógica (`activo`) para conservar historial.
CREATE TABLE horarios_atencion (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lavadero_id uuid NOT NULL,
  dia_semana integer NOT NULL CHECK (dia_semana BETWEEN 1 AND 7),
  apertura time NOT NULL,
  cierre time NOT NULL,
  activo boolean NOT NULL DEFAULT true,
  creado_en timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT ck_horarios_atencion_rango CHECK (apertura < cierre)
);

-- Una sola franja activa por lavadero, día y apertura: el PUT reemplaza la
-- semana completa y la baja lógica previa libera el índice.
CREATE UNIQUE INDEX ix_horarios_atencion_franja
  ON horarios_atencion (lavadero_id, dia_semana, apertura)
  WHERE activo;

CREATE INDEX ix_horarios_atencion_lavadero_dia
  ON horarios_atencion (lavadero_id, dia_semana)
  WHERE activo;

-- Servicios que atiende cada puesto (slice-17, D-17.3). Sin filas = el puesto
-- atiende todos los servicios activos del lavadero.
CREATE TABLE puestos_tipos_lavado (
  puesto_id uuid NOT NULL REFERENCES puestos(id) ON DELETE CASCADE,
  tipo_lavado_id uuid NOT NULL REFERENCES tipos_lavado(id) ON DELETE CASCADE,
  PRIMARY KEY (puesto_id, tipo_lavado_id)
);

CREATE TABLE turnos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lavadero_id uuid NOT NULL,
  puesto_id uuid NOT NULL REFERENCES puestos(id),
  cliente_id uuid NOT NULL,
  tipo_lavado_id uuid NOT NULL REFERENCES tipos_lavado(id),
  rango tsrange NOT NULL,
  estado turno_estado NOT NULL DEFAULT 'pendiente_pago',
  origen turno_origen NOT NULL,
  precio_total numeric(10,2) NOT NULL,  -- congelado al reservar (slice-13)
  precio_sena numeric(10,2) NOT NULL,
  cancelado_por text NULL               -- 'cliente' | 'administrador' (slice-14)
    CHECK (cancelado_por IN ('cliente', 'administrador')),
  mp_preference_id text,
  idempotency_key text,            -- SHA-256 del intento de reserva (slice-01, ver §4.1)
  expira_en timestamptz,           -- vence el bloqueo del pendiente_pago (slice-01)
  creado_en timestamptz NOT NULL DEFAULT now(),
  confirmado_en timestamptz,
  cerrado_en timestamptz,

  CONSTRAINT turnos_no_solapamiento
    EXCLUDE USING gist (
      puesto_id WITH =,
      rango WITH &&
    )
    -- Slice-01: el pendiente_pago vigente BLOQUEA su intervalo (regla de
    -- producto, ver §10.8). El índice parcial no puede evaluar `now()`: la
    -- condición temporal (expira_en > now()) vive en la consulta de
    -- disponibilidad y la liberación la ejecuta el worker al transicionar a
    -- 'expirado' (el UPDATE recalcula el predicado).
    WHERE (estado IN ('confirmado', 'en_curso', 'pendiente_pago'))
    DEFERRABLE INITIALLY IMMEDIATE
);

-- Idempotencia de la reserva (SPECS/slice-01 §3): la clave solo existe mientras
-- la transacción original dejó el turno pendiente y dentro del índice anterior.
CREATE UNIQUE INDEX turnos_idempotency_unicos
  ON turnos (idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE TABLE comprobantes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  turno_id uuid NOT NULL UNIQUE REFERENCES turnos(id),
  hash text NOT NULL UNIQUE,           -- SHA-256 del token: búsqueda, unicidad y canje
  token_cifrado text NOT NULL,         -- token cifrado simétricamente (AES-GCM); NUNCA el claro en reposo
  expira_en timestamptz NOT NULL,
  usado_at timestamptz,
  validado_offline boolean NOT NULL DEFAULT false,
  creado_en timestamptz NOT NULL DEFAULT now()
);

-- Registro idempotente del evento de pago (slice-01, T-11). El INSERT de la
-- fila y la transición del turno van en el MISMO SaveChangesAsync: o hay pago
-- registrado y estado transitado, o no hay ninguno (SPECS/slice-01 §3).
CREATE TABLE pagos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  turno_id uuid NOT NULL REFERENCES turnos(id),
  mp_payment_id text NOT NULL UNIQUE,
  tipo_evento text NOT NULL,   -- 'payment' | 'plan' (evento IPN notificado)
  resultado text NOT NULL,     -- 'approved' | 'pending' | 'rejected' | ... (estado MP)
  procesado_en timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT pagos_un_pago_por_turno UNIQUE (turno_id)
);

-- Registro del reintegro prometido al cliente (slice-14). La cancelación lo
-- crea en 'pendiente' (o 'no_aplica' si no había seña); el worker del slice-15
-- lo lleva a 'procesado' o 'fallido'. Nunca es la fuente de verdad del cobro:
-- el dinero lo mueve la pasarela y este registro refleja el resultado.
CREATE TABLE reembolsos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  turno_id uuid NOT NULL REFERENCES turnos(id),
  estado text NOT NULL,      -- 'pendiente' | 'procesado' | 'fallido' | 'no_aplica'
  motivo text NOT NULL,      -- 'cliente_en_plazo' | 'cliente_fuera_de_plazo' | 'sin_pago'
  monto numeric(10,2) NOT NULL,
  creado_en timestamptz NOT NULL DEFAULT now(),
  procesado_en timestamptz,
  CONSTRAINT reembolsos_un_reembolso_por_turno UNIQUE (turno_id)
);

CREATE TABLE outbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tipo text NOT NULL,
  payload jsonb NOT NULL,
  publicado_en timestamptz,
  creado_en timestamptz NOT NULL DEFAULT now()
);
```

> El invariante "un comprobante no se canjea dos veces" no se expresa como `CHECK` sino por procedimiento: `usado_at IS NULL` es la precondición de la transición `confirmado → en_curso`, y esa transición se ejecuta dentro de una transacción que re-lee la fila. Un `CHECK` no serviría porque no puede leer el estado concurrente. El canje offline se materializa con `validado_offline = true` y se reconcilia contra el servidor al reconectar; el comportamiento exacto de esa reconciliación depende de la ventana de canje abierta (§10.4). El flujo completo, de la caché de hashes a la reconciliación, está en D8 de [`DIAGRAMAS.md`](./DIAGRAMAS.md).
>
> El token nunca se persiste en claro: `hash` (SHA-256) sirve para localizar y canjear, y `token_cifrado` (AES-GCM) para re-servir el comprobante al cliente. El par separa el secreto de búsqueda del secreto recuperable: comprometer uno no expone el otro (slice-02, §4.2).

### 4.2 Decisiones de diseño con carga sobre las reglas

- **`rango` es `[inicio, fin)`**: un turno que termina 11:30 y otro que arranca 11:30 no se solapan. Semántica estándar de rangos PostgreSQL.
- **`rango` es `tsrange` (sin zona) y el resto de las columnas temporales son `timestamptz`**: la exclusión compara horarios locales ya convertidos, mientras que los timestamps se guardan en UTC puro. La conversión es responsabilidad exclusiva del backend. Detalle completo en §10.6 (decisión de huso horario).
- **`DEFERRABLE INITIALLY IMMEDIATE`**: la violación se detecta en el `INSERT`, no en el `COMMIT`, de modo que el conflicto se mapea a `409 slot_ya_ocupado` con el detalle del rango existente que colisionó.
- **Estados dentro / fuera del predicado**: bloquean `confirmado`, `en_curso` y `pendiente_pago` **vigente** (`expira_en > now()`). Liberan `finalizado`, `cancelado`, `no_presentado` y `expirado`. El `pendiente_pago` vencido **no** sale del índice solo: los índices parciales no se re-evalúan con el paso del tiempo. La liberación la hace el worker transicionando a `expirado` (slice-01, SPECS/slice-01 §3).
- **`turnos.expira_en + turnos.idempotency_key`**: `expira_en` es el TTL de la seña (`Pagos:TtlReservaMinutos`, 5 min) que el worker convierte en `expirado`; `idempotency_key` es el SHA-256 (`clienteId, puestoId, tipoLavadoId, inicioUtc, finUtc`) que hace idempotente la reserva (SPECS/slice-01 §3). **La clave sólo vive mientras el turno es un intento vivo**: `Turno.TransicionarA` la pone en `null` al entrar en un estado terminal (`cancelado`, `expirado`, `no_presentado`, `finalizado`), de modo que volver a reservar el mismo puesto y horario crea un turno nuevo con su propio checkout. El índice único es **parcial** (`CREATE UNIQUE INDEX turnos_idempotency_unicos ... WHERE idempotency_key IS NOT NULL` en §4.1): el `23505` queda reservado al reintento de un intento vivo y el `23P01` al intento de otro cliente sobre un slot todavía ocupado; el servicio captura ambos y reconsulta por la clave (SPECS/slice-01 T-14). La migración `20261208120000_LiberarIdempotenciaEstadosTerminales` backfillea la liberación en las filas que ya estaban cerradas. Ambos timestamps son UTC.
- **`btree_gist`** es imprescindible: la exclusión mezcla igualdad (`puesto_id WITH =`) con solapamiento de rango, y GiST solo no indexa `uuid`.
- **`pagos.mp_payment_id UNIQUE`** es la idempotencia del webhook a nivel de base de datos: una notificación duplicada responde `200` sin re-transicionar (SPECS/slice-01 T-18).
- **`pagos` con `UNIQUE (turno_id)`**: un turno no puede tener dos pagos asociados; la confirmación ocurre en el mismo `SaveChangesAsync` que el INSERT del pago.
- **`reembolsos` con `UNIQUE (turno_id)`**: un turno tiene a lo sumo un reintegro registrado (slice-14, D-14.7). La cancelación del cliente escribe la fila en la misma transacción que la transición a `cancelado`, así que no existe turno cancelado con reintegro pendiente de registrar. `monto` es el importe que la pasarela debe devolver; `estado` refleja el resultado (`pendiente`, `procesado`, `fallido`, `no_aplica`), no la intención.
- **`turnos.cancelado_por`** (`cliente` | `administrador`, nullable): distingue la cancelación que genera reintegro (cliente, según política) de la administrativa, que nunca lo genera (D-14.9). Es nullable porque los turnos previos al slice-14 se backfillearon a `administrador` y los turnos vigentes todavía no están cancelados.
- **`comprobantes` con `UNIQUE (turno_id)`**: un turno confirmado tiene exactamente un comprobante (slice-02, US-C08 CA-8.1); la emisión ocurre en el mismo `SaveChangesAsync` que `pendiente_pago → confirmado`. `hash` y `token_cifrado` son columnas distintas: el canje y la unicidad usan el hash; el hash único impide además emitir dos veces el mismo token. El canje es único por `usado_at IS NULL` evaluado en la misma transacción que `confirmado → en_curso`, la única transición que dispara RB-3 (slice-02 §3).
- **`outbox` escrita en la misma transacción** que el cambio de estado: garantiza que si el estado cambió, el evento existe.
- **`horarios_atencion` sin filas = cerrado** (slice-17, D-17.1/D-17.2). No existe un horario 24/7 implícito: la ausencia de franjas para un día significa que el lavadero no atiende ese día, y `GET /slots` responde `abierto: false`. El alta de administrador siembra lun–sáb 08:00–20:00 (`Horarios:PorDefecto`) en la misma transacción que el lavadero, y la migración backfilleó esa misma semana a los lavaderos existentes. Una migración no lee configuración de la app: los literales del backfill son fijos a propósito.
- **Una franja activa por `(lavadero_id, dia_semana, apertura)`** (índice único parcial por `activo`): el `PUT` reemplaza la semana completa con baja lógica y alta, en dos `SaveChanges` dentro de la misma transacción, para que el índice no choque con la fila saliente.
- **`puestos_tipos_lavado` sin filas = todos los servicios** (slice-17, D-17.3). La tabla puente restringe qué tipos de lavado puede atender un puesto; la ausencia de filas es "sin restricción", no "no atiende nada". Esa semántica vive en una única consulta (`PuestoAtiendeTipoAsync`) que consumen tanto la grilla de slots como la reserva.
- **Las reglas temporales no se duplican en el cliente** (slice-17, D-17.12): anticipación mínima (`Agenda:AnticipacionMinimaMinutos`, 5 min), horizonte máximo (`Agenda:HorizonteMaximoDias`, 7 días), pertenencia de puesto/tipo, horario de atención y compatibilidad se validan en el servidor antes de crear la preferencia de pago. La grilla (`GET /slots`) es la vista de esas reglas; Flutter solo pinta lo que recibe.

## 5. Máquina de estados de `Turno`

```
                  ┌───────────────────────────┐
   reservar ─────►│  pendiente_pago           │  (bloquea puesto mientras vigente)
                  └───────┬──────────┬────┬───┘
        webhook verificado│          │    │ vencimiento TTL (worker)
       (seña aprobada)    ▼          ▼    ▼
                 ┌──────────────┐  ┌──────────────┐ ┌──────────────┐
                 │  confirmado  │  │  cancelado   │ │  expirado    │
                 └────┬─────┬────┘  └──────────────┘ └──────────────┘
        validar QR    │     │                                    (no ocupa puesto)
                      ▼     ▼
              ┌──────────┐ ┌──────────────────┐
              │ en_curso │ │  no_presentado   │
              └────┬─────┘ └──────────────────┘
                   ▼
             ┌───────────┐
             │ finalizado│
             └───────────┘
```

> **Demanda espontánea (slice-22).** `RegistrarDemandaEspontanea` elige el estado inicial según el medio de seña. **Efectivo:** nace `confirmado` y el comprobante se emite en la misma transacción (ocupa el puesto y tiene token de presencia de inmediato, RB-1/RB-3). **Mercado Pago:** nace `pendiente_pago` con TTL y preferencia, y el webhook lo confirma igual que una reserva. Ya no inserta en `en_curso`.
>
> **Cancelación de un turno confirmado (slice-14).** El diagrama no dibuja la flecha `confirmado → cancelado`, pero existe: la dispara la cancelación del cliente (con evaluación de reintegro, D-14.6) o la del administrador (sin reintegro, D-14.9). El turno libera el puesto en la misma transición.

Transiciones permitidas y su único disparador:

| De | A | Disparador | Autorizado a ejecutarla |
|----|----|-----------|--------------------------|
| — | `pendiente_pago` | `ReservarTurno` (reserva con seña) o `RegistrarDemandaEspontanea` con `MedioSena = MercadoPago` (slice-22) | Application |
| — | `confirmado` | `RegistrarDemandaEspontanea` con `MedioSena = Efectivo` (slice-22; emite comprobante en la misma transacción) | Application |
| `pendiente_pago` | `confirmado` | Webhook MP con firma válida + `approved`, o respaldo del worker | `Pagos` |
| `pendiente_pago` | `cancelado` | Pago rechazado o cancelación del cliente | `Pagos` |
| `confirmado` | `cancelado` | Cancelación del cliente (evalúa reintegro) o del administrador (sin reintegro) | `Turnos` |
| `pendiente_pago` | `expirado` | Vencimiento del TTL (`expira_en <= now()`) por el worker | worker |
| `confirmado` | `en_curso` | Canje del comprobante (RB-3) | `Comprobantes` |
| `confirmado` | `no_presentado` | Vencimiento de la ventana de llegada | `Turnos` |
| `en_curso` | `finalizado` | Cierre de atención | `Turnos` |
| `expirado` | * | **no** (terminal; un pago tardío no revive, RB-1) | — |

Cualquier otra transición lanza `TurnoTransicionInvalida`. El campo `Turno.TransicionarA(estado)` es la única forma de cambiar el estado y valida contra esta tabla.

## 6. Trazabilidad a las reglas inviolables

| Regla | Mecanismo | Test de regresión |
|------|-----------|-------------------|
| **RB-1** Seña obligatoria | `pendiente_pago` **vigente** está dentro del predicado del `EXCLUDE`: bloquea. La transición a `confirmado` solo la ejecuta el webhook con firma HMAC-SHA256 válida o el worker de respaldo verificado. El retorno del navegador del cliente no transiciona nada. `expirado` es terminal: el pago tardío no revive. | Un turno `pendiente_pago` vigente bloquea el slot (2.º pendiente → 409). `ConfirmarTurnoSinPago` lanza `TurnoTransicionInvalida`. Webhook con firma inválida devuelve 401 y no transiciona. Pago tardío sobre `expirado` no revive. |
| **RB-2** Sincronización | Reservas y demanda espontánea escriben la misma tabla `turnos`, distinguidas por `origen`. Disponibilidad = consulta a esa tabla: los `pendiente_pago` vigentes cuentan como ocupados (`expira_en > now()`). El `UPDATE` del worker a `expirado` recalcula el índice parcial y libera el box. El evento sale por `outbox` en el mismo commit (SignalR, §7.3). | La espontánea crea un turno `en_curso` y la disponibilidad integra `app` y `espontanea` por igual; un cliente del grupo del lavadero recibe el evento por SignalR sin recargar. Reserva y espontánea solapadas en el mismo puesto → 409 `slot_ya_ocupado`. La expiración del worker libera el box y encola su evento en el mismo commit. |
| **RB-3** Validación en destino | `comprobantes` con `UNIQUE (turno_id)`, `hash` SHA-256 de un token de alta entropía, `token_cifrado` (AES-GCM), `expira_en` y `usado_at`; el canje es único por `usado_at IS NULL` en la misma transacción que `confirmado → en_curso`. Validación online contra el servidor; caché de hashes del día en el panel para operar sin red, con reconciliación posterior (servidor autoridad). | Segundo canje del mismo comprobante devuelve 409. Dos canjes concurrentes: uno gana, otro 409. Comprobante vencido rechazado. Comprobante de otro lavadero rechazado. El claro del token no aparece en la base. |

## 7. Integraciones

### 7.1 Contratos (puertos en `Domain`)

```csharp
public interface IPasarelaPagos
{
    Task<string> CrearPreferenciaAsync(PreferenciaPago pref, CancellationToken ct);
    Task<ResultadoVerificacionPago> VerificarPagoAsync(string pagoIdExterno, CancellationToken ct);
}

public interface IGeocodificador
{
    Task<Coordenadas?> GeocodificarAsync(string direccion, CancellationToken ct = default);
}

public interface IBusquedaLavaderos
{
    Task<IReadOnlyList<LavaderoCercano>> BuscarCercanosAsync(
        double latitud, double longitud, int radioMetros,
        DateTime ahoraUtc, CancellationToken ct = default);
}
```

> **Separación decidida en slice-07 (D-08.3/D-08.4).** La búsqueda por proximidad no pasa por un proveedor externo: la resuelve `ConsultaBusquedaLavaderos` con Haversine sobre `lavaderos.latitud`/`longitud`. `IGeocodificador` queda acotado a **texto → coordenadas**; su stub lanza `ProveedorMapasNoConfiguradoException` (⇒ `503 proveedor_mapas_no_configurado`) y devuelve `null` cuando el proveedor no encuentra la dirección.
>
> **Implementación vigente (slice-16).** El puerto lo implementa `GeocodificadorMapTiler`, que se registra en DI **sólo** cuando existe `Mapas:ApiKey`. Normaliza la dirección, cachea 100 entradas por 1 h y usa un timeout de 4 s; el stub queda como fallback cuando falta la key. El detalle está en §7.4.

`ResultadoVerificacionPago` es un discriminante explícito: `Aprobado`, `Pendiente`, `Rechazado`. No se modela como booleano porque los tres caminos producen efectos distintos en la máquina de estados.

El único cliente Flutter cubre cliente y administrador, differentiated por rol en el login. La autorización se resuelve **siempre** en el servidor: el token del administrador habilita los endpoints de `Turnos`, `Comprobantes` y `Metricas`; el cliente nunca recibe esos permisos por confianza en el dispositivo.

**Sesión de usuario (slice-05, decidida).** La autenticación emite un **JWT** (HS256; `Jwt:ClaveSecreta` por entorno, **nunca** en el repositorio) con los claims `sub` (id de `usuarios`), `rol` (`cliente` \| `administrador`) y `lavaderoId` (solo para administradores). El servidor valida firma, `iss`, `aud` y `exp`, y resuelve la autorización: sin sesión ⇒ `401`; rol fuera de alcance o administrador sobre otro lavadero ⇒ `403`. Flutter solo refleja el permiso. El ownership por **sub-recurso** (`puestoId`/`turnoId` ajeno dentro del lavadero de ruta) sigue devolviendo `404` (D-04.7 de slice-04).

**Ownership de recursos de cliente (slice-05b, decidida).** Cuando la ruta **no nombra un lavadero** (por ejemplo `GET /api/turnos/{id}/comprobante`), la autorización no puede comparar contra el `{id}` de ruta: compara el vínculo del token con el del recurso. El cliente accede solo si su claim `clienteId` coincide con el `cliente_id` del turno; el administrador, solo si su `lavaderoId` coincide con el lavadero del turno. Cualquier otro caso —incluido un `id` inexistente— devuelve **`404` homogéneo**, para que el UUID no funcione como oráculo de existencia. El `403 no_es_propietario` queda reservado a las rutas que ya nombran el lavadero.

**Alta de cuentas (slice-08, decidida).** El registro es **anónimo** y crea la cuenta y la sesión en la misma llamada: `POST /api/registro/cliente` (nombre, usuario y contraseña) y `POST /api/registro/administrador` (datos de la cuenta, nombre del lavadero y su ubicación). Ambos responden `201` con un token emitido por `IEmisorToken` que trae los mismos claims del login (`sub`, `rol` y `clienteId` o `lavaderoId`), de modo que la UI no necesita autenticarse dos veces. El alta de administrador es **atómica**: crea `lavaderos` y `usuarios` en una sola transacción, y el lavadero nace sin puestos ni tipos de lavado. La contraseña se guarda siempre con PBKDF2 y nunca viaja de vuelta. No hay verificación de contacto ni límite de intentos: ambos quedan diferidos.

### 7.2 Mercado Pago

- **SDK**: paquete NuGet oficial **`mercadopago-sdk` 3.7.1** (owner `MercadoPago`, net8.0). El paquete `MercadoPago` homónimo es legacy de terceros y no se usa. Todo el SDK queda aislado detrás de `IPasarelaPagos` (slice-15, D-15.1).
- **Preferencia de pago** creada por `IPasarelaPagos.CrearPreferenciaAsync` con `PreferenceClient`: item en ARS, `external_reference = turnoId`, `notification_url`, `back_urls` (success/failure/pending), `auto_return=approved` y `X-Idempotency-Key: turno-{turnoId}`, de modo que un reintento no cree una preferencia nueva.
- **Verificación de firma**: `WebhookSignatureValidator.EsValida(xSignature, xRequestId, dataId)`. El manifiesto exacto es `id:{data.id};request-id:{x-request-id};ts:{ts};` (con el punto y coma final), la comparación es HMAC-SHA256 en hexadecimal y en tiempo constante, y se rechaza si el timestamp excede la tolerancia configurada. Documentación verificada vía Context7 contra `/websites/mercadopago_mx_developers_es` (el manifiesto anterior, `data.id:x-request-id:ts`, estaba mal transcrito). Sin `Pagos:WebhookSecret` no hay secreto de respaldo: toda firma se rechaza con **401**.
- **Estados**: `approved` → `confirmado`. Cualquier otro estado (`pending`, `rejected`, `in_process`, `charged_back`) deja el turno en `pendiente_pago` o lo lleva a `cancelado` según corresponda.
- **Respaldo y expiración**: si el webhook no llega, el worker pasa la ventana de respaldo (`Pagos:VentanaRespaldoMinutos`, 3 min) consultando a la pasarela por `external_reference` (`BuscarPagoPorTurnoAsync`), no por el id de preferencia (corregido en slice-15, T-153). Si tampoco resuelve, a los `Pagos:TtlReservaMinutos` (5 min) el turno `pendiente_pago` vence a `expirado`. El ciclo de expiración local es aislado de la llamada de red: un timeout de la pasarela no retrasa la liberación de los boxes vencidos (SPECS/slice-01 T-21).
- **Reembolsos (slice-15)**: `ReembolsarAsync` ejecuta el reintegro total (sin body) o parcial (`amount`), con `X-Idempotency-Key: reembolso-{reembolsoId}`; valida el monto contra el pago y la ventana de 180 días. `WorkerReembolsos` reclama pendientes con `FOR UPDATE SKIP LOCKED` y lease de 5 min, aplica backoff `1,5,15,60,240` min con jitter y cierra en `procesado` o `fallido` tras 5 intentos. Un reintegro aceptado pero no confirmado se reconcilia con `ConsultarReembolsoAsync` usando `mp_refund_id` (D-15.4, D-15.5).
- **Pre-chequeo de pago (slice-23)**: `CancelacionClienteServicio` sólo genera reintegro si el turno estaba `confirmado` **y** `ObtenerPagoAprobadoAsync(...)` devuelve un pago; si no, la cancelación devuelve `NoAplica`/`SinPago` y no crea fila de reembolso. Evita reintegros fantasma sobre turnos sin pago aprobado (seña en efectivo o pendiente expirado). El cliente refresca «Mis turnos» cada 10 s mientras haya un reintegro `pendiente` (`intervaloPollingReembolsoProvider`) y detiene el polling al no quedar ninguno.
- **Webhook de reembolsos**: los eventos de reintegro son una **señal**, no una fuente de verdad. Sólo adelantan el próximo intento del reembolso pendiente (`SenalarVencimiento`); el monto y el estado salen siempre de la consulta a la pasarela (D-15.6). Duplicados y eventos fuera de orden responden `200` sin efectos.
- **Configuración**: desde el **slice-20 (D-20.6) ninguna credencial impide arrancar** en ningún entorno. `Pagos:WebhookSecret` y `Pagos:UrlNotificacion` siguen vigentes para el webhook. El **worker de reembolsos** se registra con las credenciales de cobro de la sección `MercadoPago` (`ClientId`, `ClientSecret`, `ClaveTokens`, evaluadas por `OpcionesVinculacionMp.CredencialesDeCobroFaltantes()`): son las que permiten refrescar y descifrar el token del lavadero que ejecuta el reintegro. Sin ellas el arranque no se bloquea, se emite un warning con los nombres faltantes y los reembolsos quedan `pendiente`. `Pagos:AccessToken` es el token global **obsoleto**: no interviene en ningún cobro ni en la condición del worker. La pasarela (`PasarelaPagosMercadoPago`) está registrada siempre y recibe el **token del lavadero** por llamada (§7.2.1). `Pagos:UrlRetorno` conserva las back_urls de Checkout Pro.
- **Hardening del worker (slice-15/slice-20)**: un token que no se puede descifrar (`TokenMpInvalidoException`), la falta de `MercadoPago:ClaveTokens` (`InvalidOperationException`) o la app sin configurar marcan **esa** fila como `fallido` con el motivo (`reembolso.UltimoError`); el tick sigue con el resto del lote en vez de abortar y dejar filas reclamadas hasta vencer el lease.
- **Configuración del OAuth por lavadero (slice-20.1)**: sección `MercadoPago` con `ClientId`, `ClientSecret`, `RedirectUri` (callback registrado en la app de MP; debe apuntar al origen público de la API) y `ClaveTokens` (clave AES-GCM base64 de 32 bytes, como `Comprobantes:ClaveCifrado`). Sin estas claves la vinculación responde `503 vinculacion_no_configurada` y el resto de la API funciona normal.

#### 7.2.1 Vinculación OAuth por lavadero y token por cuenta (slice-20)

- **Cada lavadero es su propia cuenta de Mercado Pago.** El panel ofrece `GET /api/lavaderos/{id}/mercadopago/oauth/conectar` (JWT de propietario), que arma la url de consentimiento con `state` firmado (HMAC, 10 min) y lo guarda en la fila del lavadero. El `GET /api/mercadopago/oauth/callback` es **anónimo**: valida el `state`, intercambia el código por tokens, los cifra (AES-GCM con `MercadoPago:ClaveTokens`) y persiste `mp_access_token`, `mp_refresh_token` y `mp_user_id` en la fila del lavadero; redirige al panel con `?mp=ok` o `?mp=error`.
- **Token por llamada:** `IPasarelaPagos` gana `accessToken` en los 5 métodos; la reserva, el webhook, los reembolsos y el respaldo obtienen el token con `IObtenedorTokensMp` (`VinculacionMpServicio`), que descifra el token vigente del lavadero o lanza `MercadoPagoNoVinculadoException`. Un `401` de la API (`PasarelaTokenInvalidoException`) dispara `RefrescarTokenAsync` y **un** retry; si el refresh falla, el lavadero queda desvinculado (motivo persistido) y nada se confirma (RB-1).
- **Webhook:** el lavadero se resuelve **antes** de verificar — por la fila `Pago` con ese `mp_payment_id` (avisos duplicados/tardíos) o por el `user_id` del payload → `lavaderos.mp_user_id`. Si no es resoluble ⇒ `TurnoNoEncontrado` (200, sin efectos). Un token no verificable con vínculo caído responde `503 verificacion_no_disponible`: Mercado Pago reintenta.
- **Suscripción mensual (mock):** el alta del lavadero la deja pendiente; `POST /api/lavaderos/{id}/suscripcion/pagar` la activa (409 si ya activa, 403 ajeno). `GET /api/lavaderos/{id}/perfil` expone `{ suscripcionActiva, suscripcionVenceEl, mercadopagoVinculado }` al panel.

Flujos: la reserva con seña (preferencia → webhook verificado → confirmación → outbox) está en D3, y la ejecución de reembolsos en D4. Ambos en [`DIAGRAMAS.md`](./DIAGRAMAS.md).

### 7.3 Tiempo real (SignalR)

Un solo Hub (`DisponibilidadHub`, ruta `/hubs/disponibilidad`) con **un grupo por lavadero y por tipo de suscripción**. Todos los grupos se derivan del `lavaderoId` y todos exigen la misma autorización: rol `administrador` y claim `LavaderoId` igual al de la ruta (si no, `HubException("no_es_propietario")`).

| Grupo | Método de unión / salida | Evento | Payload |
|-------|--------------------------|--------|---------|
| `lavadero-{id}` | `UnirseALavadero` / `SalirDeLavadero` | `disponibilidadActualizada` | `{ turnoId, lavaderoId, puestoId, puestoNombre, origen, estado, desde, hasta }` |
| `agenda-{id}` | `UnirseAAgenda` / `SalirDeAgenda` | `agendaActualizada` | `{ turnoId, lavaderoId, puestoId, origen, estado, inicioUtc, finUtc }` |
| `metricas-{id}` | `UnirseAMetricas` / `SalirDeMetricas` | `metricasActualizadas` | `{ lavaderoId, fecha, generadoEn }` (señal de invalidación, §7.6) |

- `SalirDe(lavaderoId)` del puerto Flutter invoca las tres salidas: un socket que se va no deja grupos huérfanos.
- **Nombre legible del puesto (slice-23).** `IntervaloOcupado` y `DisponibilidadItem` publican `puestoNombre`. El publicador enriquece el payload de ocupación con una caché por lote y lo reenvía como **string serializado** con las mismas `OpcionesPayload`, para no romper la serialización `snake_case` de los enums. El cliente lo muestra y, si falta, cae al UUID sin romper el parseo.
- Los eventos se publican desde la outbox: un worker lee las filas no publicadas (orden `creado_en`), las envía al grupo y marca `publicado_en` (entrega *at-least-once*).
- **Fan-out y aislamiento (slice-18).** El publicador deriva `metricasActualizadas` de las filas `ocupacion_cambiada` y `agenda_cambiada` que ya emite, y agrega el tipo `metricas_cambiada` para los cambios de capacidad. La pata de métricas va en su propio `try/catch` con log de advertencia: si falla, **no** impide marcar la fila ni publicar los eventos primarios. Es *best-effort* a propósito; el dato sigue disponible por REST (§7.6). El recorrido completo del fan-out a los tres grupos está en D5 de [`DIAGRAMAS.md`](./DIAGRAMAS.md).
- El cliente usa reconexión automática. Al reconectar, **re-suscribe y pide un snapshot completo** de disponibilidad mediante `SolicitarSnapshot(lavaderoId)`, y re-une los grupos de agenda y métricas que tenía activos. Es un requisito de cierre del rol `frontend`: si la conexión en tiempo real se pierde, la UI debe degradar con claridad y nunca mostrar disponibilidad inventada.

### 7.4 Mapas y geolocalización

**Búsqueda por proximidad (slice-07, D-08.2…D-08.4).** La búsqueda por latitud/longitud **no** depende de un proveedor externo: se resuelve en la base local con Haversine en SQL directo sobre `lavaderos.latitud`/`lavaderos.longitud` (radio terrestre 6 371 000 m, sin PostGIS). `IGeocodificador` queda declarado con una única responsabilidad —convertir una dirección escrita en coordenadas— y su implementación stub devuelve un error explícito "proveedor no configurado" (`503 proveedor_mapas_no_configurado`), nunca un resultado vacío. Ningún módulo depende de un proveedor concreto: el slice-16 agregó la implementación MapTiler sin tocar el flujo de reserva. Las claves de API van solo por variables de entorno.

**Proveedor y mapa (slice-16, D-16.1…D-16.7).** El proveedor es **MapTiler**, tanto para teselas como para geocodificación.

- El contrato de `GET /api/lavaderos/cercanos` expone `latitud` y `longitud` por resultado (cambio aditivo, sin migración) para que el cliente pueda ubicar los pines.
- `GeocodificadorMapTiler` se registra cuando existe `Mapas:ApiKey` (server-side). Normaliza la dirección (minúsculas, sin puntuación, espacios colapsados), cachea 100 entradas por 1 h y usa un timeout de 4 s. `404`/sin resultados ⇒ `null` (`404 direccion_no_encontrada`); fallo del proveedor, timeout o 5xx ⇒ `503 proveedor_mapas_no_disponible`. Sin key se conserva el stub (`503 proveedor_mapas_no_configurado`).
- El cliente usa `flutter_map`; las teselas se resuelven en `ConfiguracionTeselas` (slice-21, D-21.8): con `--dart-define=MAPS_API_KEY` usa MapTiler `streets-v2`; sin key usa el raster estándar `https://tile.openstreetmap.org/{z}/{x}/{y}.png` (sin subdominios). La key de teselas es pública por naturaleza y se inyecta en el build, restringida por package/bundle y cuota. La **atribución** (`© OpenStreetMap contributors` o `© MapTiler · © OpenStreetMap contributors`) es obligatoria y se dibuja con `RichAttributionWidget`.
- La ubicación del cliente se obtiene con `geolocator` y permisos *when-in-use*. Los estados denegado, denegado permanentemente, servicio apagado y timeout se muestran con un mensaje y **nunca bloquean** la búsqueda: queda el centro por defecto y la búsqueda por dirección.
- Los pines muestran nombre, distancia y disponibilidad; la selección se sincroniza con la lista (pin → scroll a la tarjeta, tarjeta → centrar el mapa) y cada pin expone `Semantics`. Si las teselas fallan se muestra un banner y no se inventa disponibilidad.

**Seguimiento y rutas (slice-21).** El buscador pasa a mapa a pantalla completa + hoja arrastrable (`DraggableScrollableSheet` 30 %/12 %/85 %) + FAB, conservando los identificadores estables del slice-16.

- **Punto azul.** `ServicioUbicacion.seguirUbicacion()` emite primero el permiso y después cada posición (`accuracy: high`, `distanceFilter: 10 m`, sin `timeLimit`). `PantallaBusqueda` arranca el seguimiento al montarse **sólo si `permisoConcedido()`** ya es `true` (consulta silenciosa, D-21.14): con permiso denegado no hay diálogo ni error hasta que el usuario toca «mi ubicación»/FAB. La suscripción se cancela en `dispose` y en `AppLifecycleState.paused`; en web exige contexto seguro (HTTPS o localhost). La lectura puntual (`obtenerUbicacion`) aplica **el mismo guard** de contexto seguro (con `mensajeSinHttps` como motivo) y degrada a `noDisponible` cualquier fallo de la plataforma, incluidos los `Error` (que no son `Exception`): el gesto explícito nunca queda sin respuesta. El marcador es el punto azul con la etiqueta visible «Tu ubicación» encima; el `Marker` calcula su ancla (`Marker.computePixelAlignment`) para que el centro del punto quede clavado en la coordenada aunque la etiqueta ocupe la parte superior.
- **Auto-seguimiento.** El FAB centra a **zoom 16** (`zoomUbicacionUsuario`, el mismo del selector de alta) y activa `siguiendo` (`gps_fixed`); mientras pide la ubicación muestra un spinner y no admite otro toque, y si falla muestra un `SnackBar` con la causa y «Reintentar» (salvo permiso bloqueado, que ofrece «Abrir ajustes» y no reintento). Un arrastre o un gesto múltiple del mapa lo apaga (`my_location`) para no secuestrar la cámara (D-21.6). El controlador de cámara vive en `mapaControladorProvider` (`autoDispose`): cada montaje de la pantalla estrena su `MapController` y lo libera al salir, y los tests inyectan un doble que registra latitud, longitud y zoom.
- **Rutas OSRM.** `RutaNotifier` calcula usuario → lavadero con debounce de 300 ms, un solo cálculo en vuelo y recálculo sólo si el usuario se movió más de 50 m (D-21.9). El adaptador pega a `GET /osrm/route/v1/driving/{lon},{lat};{lon},{lat}?overview=full&geometries=geojson`, con timeout de 5 s y caché LRU de 8 entradas; **OSRM responde `[longitud, latitud]`**. Timeout, HTTP no-200, `code != Ok` o geometría vacía ⇒ `RutaNoDisponibleException`.
- **Fallback.** Un fallo no fabrica una ruta: publica `RutaNoCalculada` y el mapa dibuja una **polilínea punteada en línea recta**; la tarjeta dice «Sin ruta calculada» y la reserva sigue habilitada (D-21.10). Distancia en metros enteros bajo 1 km (`850 m`) o kilómetros con coma (`4,8 km`); tiempo al minuto entero más cercano, nunca «0 min» (483,8 s ⇒ «8 min», 20 s ⇒ «1 min»).
- **«Cómo llegar».** Abre `https://www.google.com/maps/dir/?api=1&destination=<lat>,<lng>&travelmode=driving` con `AbridorUrl` (detrás de `url_launcher`); coordenadas con `toStringAsFixed(6)`. Si el lanzador devuelve `false`, un `SnackBar` avisa y nada más se rompe (D-21.13).
- **Ubicación de administrador (slice-21, D-21.15/D-21.16).** `PantallaRegistro` muestra `SelectorUbicacion` sólo al elegir el rol lavadero. El administrador marca el punto tocando el mapa, usa «Usar mi ubicación» o escribe una dirección y toca «Ubicar en el mapa»: `GeocodificadorNominatim` (cliente, detrás del puerto `Geocodificador`) resuelve el texto y mueve el pin; un fallo muestra `aviso_geocodificacion` sin bloquear el alta. Si no hubo interacción se envía el centro mostrado inicialmente, nunca se rechaza el registro por falta de punto. Nominatim se llama con `Dio` (sin dependencia nueva), LRU de 16, throttle de 1 req/s, timeout de 5 s y `User-Agent` sólo fuera de web; `[]` ⇒ `null`, fallo ⇒ `GeocodificacionNoDisponibleException`.
- **Búsqueda híbrida por nombre o dirección (slice-21, D-21.17).** El mismo campo del buscador manda `texto` a `GET /api/lavaderos/cercanos`. El backend primero filtra `strpos(lower(nombre), lower(@texto))` o `strpos(lower(direccion), lower(@texto))` **sin radio** (`LIMIT 20`); si no hay filas cae a geocodificación + búsqueda por radio. La respuesta agrega `modo` (`ubicacion`|`direccion`|`nombre`): el cliente muestra «Resultados por nombre» y oculta «ampliar radio» en modo nombre. `strpos` no ignora tildes (limitación aceptada); sin migración, sólo parámetro y campo aditivos.
- **Privacidad.** La posición no se persiste, no se loguea y no se envía al backend; sólo salen hacia OSRM dos coordenadas redondeadas a 4 decimales (≈11 m), y el servicio público ve la IP del servidor a través del proxy (D-21.12).

### 7.5 Disponibilidad de turnos: horarios, compatibilidad y grilla (slice-17)

`GET /api/lavaderos/{id}/slots?fecha=YYYY-MM-DD&tipoLavadoId=…` es la **única** fuente de verdad de lo que se puede reservar (D-17.12). Devuelve `abierto`, las franjas del día y los slots calculados con la duración del tipo de lavado desde la apertura de cada franja.

- **Sin filas = cerrado:** un día sin `horarios_atencion` responde `200` con `abierto: false`, `franjas: []` y `slots: []`; no es un error. La UI informa «cerrado ese día» en lugar de mostrar una grilla vacía.
- **`motivo`** ∈ `ocupado` | `anticipacion` | `null`. Un slot no disponible viaja igual, con `puestosLibres` y su motivo, para que el cliente lo vea deshabilitado en vez de hacerlo desaparecer. `anticipacion` aplica si el inicio cae dentro de `Agenda:AnticipacionMinimaMinutos` (5 min); `ocupado` si ningún puesto activo y compatible queda libre.
- **`puestosLibres`** cuenta los puestos activos que atienden el tipo (sin filas en `puestos_tipos_lavado` = todos) y cuyo intervalo no colisiona con un turno vigente. La ocupación se lee de `turnos` con `IOcupacionRepositorio`, no de `IDisponibilidadConsulta`: esta última excluye `pendiente_pago` y D-17.9 exige considerarlo vigente mientras `expira_en > now()` (RB-2).
- **`puestosOcupados` (slice-23).** Cada slot publica además los **ids** de los puestos activos y compatibles que solapan un turno (reserva o demanda espontánea: el origen no cambia el cálculo). Es el detalle que permite al cliente deshabilitar el puesto puntual («· Ocupado») cuando el horario sigue disponible por otro. El cliente sólo invalida y vuelve a pedir la grilla ante `disponibilidad_actualizada`/`agenda_actualizada` (debounce de 500 ms); el servidor sigue siendo la única fuente (RB-2).
- **Horizonte:** `fecha` fuera de `[hoy, hoy + Agenda:HorizonteMaximoDias]` ⇒ `422 fuera_de_horizonte`. Un `fecha` malformado o un `tipoLavadoId` no-UUID ⇒ `400`; lavadero o tipo inexistente/inactivo ⇒ `404`.
- **Generación de la grilla (D-17.9):** desde la apertura de cada franja se avanza `DuracionMinutos`; un slot se descarta si su fin excede el cierre. Con duraciones que no dividen la franja el remanente queda sin oferta, y eso es aceptado. Ejemplo: franja 08:00–12:00 con `DuracionMinutos = 45` ofrece 08:00, 08:45, 09:30, 10:15 y 11:00; el candidato 11:45 terminaría a las 12:30 y se descarta, de modo que el tramo 11:45–12:00 queda sin oferta. El ejemplo numérico que circuló en la spec del slice-17 daba por ofertado ese último slot y era incorrecto: esta es la formulación vigente. El flujo de consulta y revalidación de la reserva está en D6 de [`DIAGRAMAS.md`](./DIAGRAMAS.md).

La reserva (`POST /api/lavaderos/{id}/turnos`) revalida todo en el servidor **antes** de insertar el turno y de crear la preferencia de Mercado Pago: pertenencia de puesto y tipo al lavadero de la ruta, anticipación, horizonte, rango dentro de una franja y compatibilidad puesto/tipo. Los rechazos son `422` (`anticipacion_insuficiente`, `fuera_de_horizonte`, `fuera_de_horario_atencion`, `puesto_incompatible`) y `404` (`puesto_no_encontrado`, `tipo_lavado_no_encontrado`); el `409 slot_ya_ocupado` queda reservado a la carrera en el `INSERT`. Una reserva inválida nunca crea una preferencia de pago (RB-1).

### 7.6 Métricas en tiempo real (slice-18)

Cierra **CA-8.3** («las métricas se actualizan en tiempo real»), que el slice-06 había diferido con D-07.9. El canal de agenda **no** se reutiliza como transporte de métricas (D-18.1/D-18.3): se agrega un evento propio, un grupo propio y una señal de invalidación, no un push de números.

- **Evento `metricasActualizadas`** (`{ lavaderoId, fecha, generadoEn }`) al grupo `metricas-{id}`. `fecha` es el día local del turno afectado (`yyyy-MM-dd`) y llega `null` cuando el cambio es de capacidad (puesto creado, activado o desactivado). No transporta importes, conteos ni PII: es una señal para que el panel vuelva a leer por REST, que sigue siendo la única fuente de verdad (D-18.2).
- **Origen.** El publicador hace fan-out de las filas de outbox que ya existen (`ocupacion_cambiada`, `agenda_cambiada`) y agrega `metricas_cambiada` para la capacidad, encolada por `GestionPuestosServicio` en la misma transacción que el cambio del puesto (D-18.3, D-18.5).
- **Aislamiento.** El envío a `metricas-{id}` va después del primario y en su propio `try/catch`: un fallo del canal administrativo se registra y se descarta, nunca impide publicar agenda/disponibilidad ni degrada RB-2 (D-18.4). La entrega es *best-effort*; el polling acota la ventana.
- **Cliente.** `PantallaMetricas` es `ConsumerStatefulWidget`: se une a `metricas-{id}`, debouncea 500 ms las ráfagas, filtra por `lavaderoId` y por fecha (un evento sin fecha aplica a cualquier día) y mantiene **un solo refresco en vuelo** con coalescencia. Además refresca con el polling de respaldo de 30 s, que corre **siempre** —también con el canal conectado— porque la foto «ahora» (puestos ocupados, tasa de ocupación) envejece sin escritura y ningún evento la corrige (D-18.6, D-18.8).
- **Frescura visible.** La cabecera muestra un indicador de canal (`indicador_tiempo_real`), un botón de refresco manual (`boton_refrescar_metricas`) y, si un refresco falla, el aviso `aviso_desactualizado` conservando los últimos datos en pantalla en lugar de reemplazarlos por un error (D-18.10, D-18.11).
- **Degradación.** Sin sesión no se abre socket y el indicador dice «Sin conexión»; la pantalla sigue funcionando por polling y REST. Si el hub nunca responde, la vista no se bloquea (CA-18.21).

El recorrido del evento primario y de la pata *best-effort* de métricas está en D5 de [`DIAGRAMAS.md`](./DIAGRAMAS.md).

### 7.7 Despliegue autónomo (slice-20)

- **Migraciones automáticas.** `Program.cs` ejecuta `context.Database.MigrateAsync()` antes de `app.Run()`: el contenedor de la API aplica las migraciones pendientes en cada arranque y registra en el log cuántas aplicó. **Se revierte la práctica de «migraciones manuales»**: no se corre `dotnet ef database update` ni scripts por fuera del contenedor; la única vía soportada es la migración al arranque (idempotente). Con el despliegue compuesto (`docker compose up -d --build`), `api` depende de `postgres` sano y la base queda al día antes de servir tráfico.
- **Servicio `web` mismo origen.** El frontend Flutter web se publica en `SRC/FRONTEND/wash_points_app/Dockerfile` (build con `ghcr.io/cirruslabs/flutter` + Nginx final) y `nginx.conf` proxya `/api` y `/hubs` hacia `http://api:8080` y sirve `index.html` (SPA, puerto 8081). El `.dockerignore` del frontend es imprescindible: sin él, `COPY . .` pisa el `package_config.json` generado en el contenedor (rutas locales de Windows) y `flutter build web` falla en todo el código, además de transferir ~1.4 GB de contexto. Al compartir origen con la API, **Production no necesita CORS**: `AddCors`/`UseCors` quedan desarrollo-only (`!IsProduction()`).
- **Arranque sin credenciales (D-20.6).** Los placeholders `MercadoPago__*` del compose van vacíos por defecto (se completan vía `.env`, plantilla en `.env.example`): el stack levanta completo sin Mercado Pago; la vinculación OAuth responde `503 vinculacion_no_configurada` hasta configurar `ClientId/ClientSecret/RedirectUri/ClaveTokens`. La trampa de configuración horneada exige `--build` siempre (§5.5).
- **Proxy de rutas OSRM (slice-21, D-21.11).** `nginx.conf` agrega `location /osrm/` con `proxy_pass https://router.project-osrm.org/`, `proxy_ssl_server_name on` y timeouts de 5 s/10 s. El cliente habla con su **mismo origen** (`http://<host>:8081/osrm/...`): no depende del CORS del servicio público, funciona igual en web y en el APK (que ya apunta a `:8081`) y centraliza acá el cambio de proveedor o el self-host de OSRM. Requiere reconstruir el contenedor `web` (`docker compose up -d --build web`); ninguna ruta ni contrato de la API cambia. El override `--dart-define=OSRM_BASE_URL` permite apuntar a otro servicio en desarrollo.

## 8. Seguridad

- Sin credenciales en el repositorio. Todo secreto por variable de entorno o secreto de Docker.
- El `AccessToken` de Mercado Pago y el `secret` de firma viven exclusivamente en la configuración del backend.
- Datos de cliente (nombre, teléfono, patente) son PII: permisos mínimos, sin payloads completos en logs, y no se exponen en respuestas de API que no los necesiten.
- El comprobante se trata como credencial: token de alta entropía (nunca enumerable), un solo uso y con expiración. En reposo **nunca** se guarda el claro: solo el `hash` SHA-256 (búsqueda/canje) y `token_cifrado` (AES-GCM, clave exclusivamente en configuración/entorno). Los endpoints de caché exponen **hashes**, jamás el token.
- El panel de administrador valida la firma del webhook antes de tocar cualquier estado.
- **Identidad (slice-05).** El token de sesión (JWT) se trata como credencial: la clave de firma vive exclusivamente en configuración/entorno y no se loguean tokens ni payloads de login. La contraseña se persiste **solo** como hash PBKDF2 con salt por usuario; nunca en claro.

## 9. Estrategia de pruebas

| Suite | Contenido |
|-------|-----------|
| `WashPoints.UnitTests` | Máquina de estados: matriz completa de transiciones válidas e inválidas. Cálculo de rangos y precios. |
| `WashPoints.IntegrationTests` | Testcontainers con PostgreSQL real. La restricción de exclusión y los índices no se verifican contra un doble en memoria. |
| Concurrencia | Dos reservas simultáneas al mismo puesto y rango: exactamente una `201`, la otra `409`. |
| Webhook | Respuesta duplicada, respuesta fuera de orden, firma inválida, timestamp vencido. Un solo pago, una sola transición. |
| RB-3 | Segundo canje rechazado. Comprobante vencido rechazado. Comprobante de otro turno rechazado. |

Criterio de cierre del rol `qa`: si alguien elimina la seña obligatoria, la sincronización o la validación de destino, **la suite debe fallar**. Un test que no falla al romper la regla no sirve.

## 10. Preguntas abiertas

Las ambigüedades de producto están en `OVERVIEW.md` y **no se resuelven por decisión técnica**: requieren al responsable del producto. Las preguntas de producto se numeran §10.1–§10.5; las decisiones técnicas de modelado, §10.6–§10.8. Varias quedaron **decididas** y se documentan aquí porque condicionan el modelado de datos de §4.

### 10.1 Cancelación y reembolso (decidida)

`OVERVIEW.md` no define qué ocurre si el cliente cancela después de pagar la seña. La política quedó fijada en `SPECS/slice-14-ciclo-cliente-cancelacion.md` (D-14.6): se reintegra el **100 %** de la seña si el cliente cancela con **120 minutos o más** de anticipación al inicio del turno (borde inclusivo); fuera de plazo no hay reintegro. Ambos parámetros son configurables (`Reembolsos:AnticipacionMinimaMinutos`, `Reembolsos:PorcentajeReintegrable`). El slice-14 **registra** el reintegro (`reembolsos` en `pendiente`/`no_aplica`); el slice-15 lo **ejecuta** contra Mercado Pago con `WorkerReembolsos`.

### 10.2 Proveedor de mapas (decidida)

**MapTiler** para geocodificación y teselas configuradas con clave. El backend usa `Mapas:ApiKey` y `Mapas:UrlBase`; el cliente recibe la key de teselas por `--dart-define=MAPS_API_KEY` (pública, restringida por package/bundle y cuota). El puerto `IGeocodificador` se mantiene: cambiar de proveedor no toca el flujo de reserva (CA-7.5). Sin key, la geocodificación responde `503 proveedor_mapas_no_configurado`; el mapa cliente conserva el raster estándar OSM con atribución y la búsqueda por coordenadas sigue funcionando. Detalle en §7.4.

### 10.3 Moneda y política de redondeo (abierta)

El modelo guarda `numeric` sin fijar moneda. `OVERVIEW.md` no la especifica.

> **Decisión de slice-06 (métricas).** Las métricas exponen **ARS** y redondean a **2 decimales** (half-up) al presentar importes. No hay migración de esquema: las señas se derivan de `turnos.precio_sena` (turnos con pago `approved` cuyo `procesado_en` cae en el día local) y el facturado de `tipos_lavado.precio_total` (turnos atendidos del día). El DTO declara `moneda: "ARS"`. La pregunta sigue **abierta** para el resto del sistema: no hay soporte multi-moneda.

### 10.4 Ventana de canje offline (decidida)

Decidida por el slice-11 (D-11.1, CA-S11.7). La ventana es el **día local del lavadero** (`yyyy-MM-dd` en `America/Argentina/Buenos_Aires`), el mismo día que consulta `GET /api/lavaderos/{id}/comprobantes/vigentes`. La caché de hashes se invalida por fecha, no por TTL: si la fecha local del teléfono no coincide con la de la caché, el modo offline se deshabilita y el panel lo informa, en vez de validar contra una foto vieja. Un canje fuera de esa ventana no se registra localmente y, si se registrara, se rechazaría al reconciliar. El flujo completo está en D8 de [`DIAGRAMAS.md`](./DIAGRAMAS.md).

### 10.5 Duración por tipo de lavado (abierta)

El modelo asume duraciones fijas declaradas en `tipos_lavado` (consecuencia directa de elegir la alternativa A). Si el negocio necesita duraciones variables, hay que revisar esta decisión.

### 10.6 Huso horario (decidida)

**Regla.** Todo se almacena en **UTC** (`timestamptz`) en la base de datos y se interpreta y muestra en la **zona local del lavadero**, `America/Argentina/Buenos_Aires`.

**Consecuencias para el modelo de datos:**

- Las columnas `timestamptz` de §4.1 (`creado_en`, `confirmado_en`, `expira_en`, `recibido_en`, …) son UTC puro. Ninguna guarda hora "local".
- `turnos.rango` se modela como `tsrange` **sin zona** con horarios ya convertidos a la zona del lavadero. Postgres aplica la exclusión sobre el valor literal: dos turnos de las 10:00 del mismo puesto chocan aunque se calcularon en franjas distintas de UTC. Un `tstzrange` con límites de zona habría hecho que la exclusión comparara instantes, que es justo lo que no se quiere al preguntar "¿hay lugar a las 10:00?".
- La conversión entre UTC y hora local es responsabilidad **solo del backend**, en una única pieza. El cliente no convierte: recibe y envía el horario ya interpretado. De lo contrario la lógica de disponibilidad se duplicaría en Flutter, que AGENTS.md §2.3 prohíbe.
- `America/Argentina/Buenos_Aires` sin horario de verano desde 2009 es un dato fijo, no una configuración por lavadero. Si algún día hay lavaderos fuera de esa zona, el huso pasa a ser un atributo del lavadero; **no** se diseña para eso hoy (YAGNI).

**Estado:** decisión cerrada. Sigue siendo una ambigüedad de `OVERVIEW.md` — el SDD no menciona husos — pero la resolvió el responsable del producto, por lo que deja de ser una pregunta abierta.

### 10.7 Catálogo: `lavaderos`, `puestos` y `clientes` sin esquema (abierta)

`§4.1` usa esas tres tablas — `turnos.puesto_id` tiene `REFERENCES puestos(id)` — pero **nunca las define**, mientras que `REQUIREMENTS/CU-05` y `US-A07` citan "§4.1 (tabla `puestos`)" como si existiera.

Para no bloquear la migración inicial del slice 0, se las creó con el mínimo indispensable, **sin columnas de negocio**:

| Tabla | Columnas creadas | Queda pendiente |
|-------|------------------|-----------------|
| `lavaderos` | `id`, `nombre`, `activo`, `direccion`, `latitud`, `longitud` | teléfono |
| `puestos` | `id`, `lavadero_id`, `nombre`, `activo` | orden |
| `clientes` | `id`, `nombre` | teléfono, patente, historial; cualquier dato es PII (AGENTS.md §3.4) |
| `usuarios` | `id`, `nombre_usuario` (único), `hash_contrasena`, `rol`, `lavadero_id` (NULL para `cliente`), `cliente_id` (NULL; FK a `clientes`, slice-05b), `activo`, `creado_en` | — (alta de credenciales **resuelta** en slice-08) |

Además quedó sin decidir si `puestos.lavadero_id` y `turnos.lavadero_id` ganan FK explícita a `lavaderos`: hoy son simples `uuid` sin constraint, igual que `tipos_lavado.lavadero_id`.

**Impacto:** ninguna regla de negocio depende de estas columnas todavía. El módulo `Catalogo` (§2.2) es el dueño de completarlas, y `architect` debe traer el esquema definitivo antes de que `US-A07` se implemente.

**Decisión de slice-05 (T-50).** La tabla `usuarios` queda **fijada** por `SPECS/slice-05-auth-y-permisos.md` (D-05.1): `id`, `nombre_usuario` único, `hash_contrasena` (PBKDF2), `rol` (`cliente`/`administrador`), `lavadero_id` (NULL para `cliente`, obligatorio para `administrador`), `activo`, `creado_en`. El resto del catálogo (`lavaderos`/`puestos`/`clientes`) sigue como estaba.

**Decisión de slice-05b (T-56).** El vínculo entre la cuenta y el cliente de negocio queda **resuelto** por `SPECS/slice-05b-ownership-comprobante.md` (D-06.1): `usuarios.cliente_id` (`uuid NULL`) con FK real `REFERENCES clientes(id) ON DELETE RESTRICT`, índice **sin** `UNIQUE` y `CHECK (rol <> 'administrador' OR cliente_id IS NULL)`. El vínculo viaja como claim `clienteId` y es la base del ownership de los recursos que no nombran lavadero (p. ej. `GET /api/turnos/{id}/comprobante`). El alta y la vinculación de credenciales siguen fuera de alcance (D-05.9).

**Decisión de slice-08 (T-81).** La provisión de credenciales queda **resuelta** por `SPECS/slice-08-registro-cuentas.md` (D-09.2/D-09.3): `POST /api/registro/cliente` y `POST /api/registro/administrador` son anónimos y devuelven `201` con un token ya emitido. El alta de administrador crea además el `lavaderos` vacío con su ubicación (`latitud`/`longitud` obligatorias, `direccion` opcional) en la misma transacción. **No se agregan columnas:** el teléfono del cliente sigue **fuera** del alcance (D-09.1) para no revertir la minimización de PII de `AGENTS §3.4`.

**Nota técnica de slice-09 (T-95), corregida en slice-12 (T-124).** `appsettings.Development.json` ya **no** contiene `Comprobantes:ClaveCifrado`: la clave vive en User Secrets (`dotnet user-secrets set "Comprobantes:ClaveCifrado" ... --project SRC\BACKEND\WashPoints.Api`) y en despliegue va por la variable `Comprobantes__ClaveCifrado`. La clave anterior quedó en el historial de git, así que se **rotó**. Sin clave, la emisión de comprobantes falla de forma explícita y no persiste un comprobante a medias (RB-1); los tests que verifican ese fallo limpian el setting con `UseSetting(..., string.Empty)` para no depender del entorno.

**Decisión de slice-10 (T-99, US-A07).** El esquema de `puestos` que necesita el ABM de administración queda **fijado** en lo que el caso de uso exige: `id`, `lavadero_id`, `nombre`, `activo` (`Puesto.cs`), con nombre único por lavadero y los conflictos `puesto_ya_existe` y `puesto_con_turnos_activos`. El panel lista, crea y activa/desactiva puestos con esas columnas; US-A07 no requiere ampliar la tabla.

**Decisión de slice-17 (T-174…T-181).** Los horarios de atención y los tipos de lavado por puesto quedan **resueltos** por `SPECS/slice-17-horarios-reglas-puestos.md`: `horarios_atencion` (`lavadero_id`, `dia_semana` 1–7, `apertura`, `cierre`, `activo`, `creado_en`) y la tabla puente `puestos_tipos_lavado` (`puesto_id`, `tipo_lavado_id`), ambas detalladas en §4.1 y con sus decisiones en §4.2. El alta de administrador siembra «Puesto 1», los dos tipos de lavado y la semana lun–sáb 08:00–20:00 en la misma transacción; la migración backfillea esa semana a los lavaderos existentes.

**Decisión de slice-18 (T-205).** El canal de métricas **no agrega columnas ni tablas**: reutiliza la outbox existente (`outbox_eventos`) con el tipo `metricas_cambiada` y la columna `payload` ya presente. `GestionPuestosServicio` escribe la fila en la misma transacción que el cambio de puesto, así que la capacidad observada y la notificación no divergen. No hay migración nueva.

**Estado:** **cerrada para lo que bloqueaba un caso de uso.** Con `puestos` fijado por el slice-10, `usuarios`/`clientes` por los slices 05, 05b y 08, y horarios/tipos por puesto por el slice-17, ningún CU depende de columnas que no existan. Quedan como deuda **no bloqueante** —nadie la consume todavía—: teléfono del lavadero y las FK explícitas de `puestos.lavadero_id`, `turnos.lavadero_id` y `tipos_lavado.lavadero_id`. El **teléfono del cliente** sigue diferido por minimización de PII (D-09.1). Resoluble por `architect` (§2.1 de AGENTS.md) sin intervención del responsable del producto, a diferencia de las 1 a 3.

### 10.8 `pendiente_pago` bloquea mientras vigente (decidida) e impacto en `REQUIREMENTS`

**Decisión de producto (slice 1).** El `pendiente_pago` **vigente** bloquea su intervalo: está dentro del predicado del `EXCLUDE`. Esto **supera a slice 0**, donde se decidió que no ocupara puesto. El bloqueo solo dura el TTL (`expira_en`, `Pagos:TtlReservaMinutos`, 5 min); el worker lo deriva a `expirado` y libera. Un pago tardío no revive (RB-1).

**Por qué cambia** (racional del slice, `SPECS/slice-01 §1`). La disponibilidad debe reflejar el tiempo comprometido: si el `pendiente_pago` no bloqueara, la UI mostraría libre un horario que el motor de base ya considera ocupado por el primer turno creado, y la reserva de un segundo cliente moriría con un `409` inexplicable en la confirmación. Con el bloqueo preventivo, el horario aparece ocupado desde que se inicia la seña, el conflicto se resuelve en la reserva (1.ª `201`, 2.ª `409`) y el TTL acotado evita puestos muertos: si la seña vence, el worker deriva a `expirado` y libera. Al ser un cambio deliberado de regla de negocio, **revierte la garantía `CA-S0.1`** del slice-00.

**Consecuencias de trazabilidad (para `analyst`).** Esta decisión invalida dos afirmaciones de la especificación funcional:

- `US-C01 CA-1.1` ("se crea sin ocupar el puesto"): queda **obsoleto**. El turno `pendiente_pago` **sí** ocupa mientras esté vigente.
- `CU-03 A3` ("a los 5 minutos"): la semántica cambia. Ya no es "pasa a `cancelado` por timeout": ahora el vencimiento introduce `expirado` como estado propio, terminal, distinto de `cancelado`.

`REQUIREMENTS/` debe actualizar esas dos afirmaciones y re-mapear las reglas RB-1/RB-2 al mecanismo nuevo; `architect` **no** modifica `REQUIREMENTS/` (AGENTS.md §2.1 y §3.3).

**Estado:** decisión cerrada por el responsable del producto (aprobó `SPECS/slice-01-reserva-sena-mp.md`). Deja de ser pregunta abierta; queda documentada aquí por su impacto en el modelado de §4 y en la especificación funcional.

## 11. Comandos de verificación

Los comandos se definen junto con la primera implementación ejecutable; se documentan aquí cuando existan (`devops`, §2.8 de AGENTS.md).

```bash
dotnet build          # compilación
dotnet test           # suite unitaria
dotnet test --filter IntegrationTests   # requiere Docker para Testcontainers
```