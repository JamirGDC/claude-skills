# 04 · Outbox transaccional, WorkerHost, idempotencia y re-drive

Cómo producir efectos sobre sistemas externos (ERP externo, gestor documental externo, correo, colas) sin perderlos ni duplicarlos, y cómo hacer que los comandos que los clientes reintentan sean idempotentes. Cubre el outbox, el WorkerHost que lo entrega, los reintentos con parking y re-drive operativo, y la idempotencia con replay de la respuesta guardada.

Léelo cuando aparezca el primer efecto externo que no puede perderse, o el primer cliente que reintenta (móvil offline, agente, integración con reintentos automáticos).

**Nivel de adopción:** todo este fichero es **Nivel 3 – Avanzado**. La idempotencia se puede adoptar sola (sin outbox) si solo hay clientes que reintentan; el outbox se puede adoptar solo (sin idempotencia) si no hay reintentos de cliente.

## Contenido

1. [Decisiones: qué usar y cuándo](#1-decisiones-qué-usar-y-cuándo)
2. [Reglas y ADRs](#2-reglas-y-adrs)
3. [Diseño de tablas y propiedad (un escritor por tabla)](#3-diseño-de-tablas-y-propiedad-un-escritor-por-tabla)
4. [Contratos: mensajes, intenciones y resultado sincronizable](#4-contratos-mensajes-intenciones-y-resultado-sincronizable)
5. [Productor: escritor por módulo y `OutboxEnqueueBehavior`](#5-productor-escritor-por-módulo-y-outboxenqueuebehavior)
6. [WorkerHost: claim, lease, reintentos, parking, despacho](#6-workerhost-claim-lease-reintentos-parking-despacho)
7. [Re-drive de efectos por operadores](#7-re-drive-de-efectos-por-operadores)
8. [Idempotencia y replay](#8-idempotencia-y-replay)
9. [Retención y purga](#9-retención-y-purga)
10. [Ejemplo completo: módulo `DocumentArchive`](#10-ejemplo-completo-módulo-documentarchive)
11. [Tests que merece la pena copiar](#11-tests-que-merece-la-pena-copiar)
12. [Checklist de implementación](#checklist-de-implementación)
13. [Errores a evitar](#errores-a-evitar)

---

## 1. Decisiones: qué usar y cuándo

### 1.1 Categoría de la llamada externa → modelo de ejecución (ADR-0010)

Cada llamada a un sistema externo se **clasifica al diseñar el flujo**, antes de programarla. La categoría no se deduce de cómo lo hacía el sistema viejo ("era fire-and-forget, luego es categoría 2" es un error típico).

| Categoría | Significado | Ejecución | ¿Commit local antes? | Outbox | Resultado al usuario |
|---|---|---|---|---|---|
| **1 · Autoritativa previa** | El externo decide si la operación local es válida o devuelve un dato imprescindible (p. ej. el ERP externo asigna el número de pedido) | Llamada **síncrona fuera de la transacción**. Si puede crear estado externo, se registra antes un intento en un ledger con su propio commit | No | No | Éxito o error inmediato |
| **2 · Efecto posterior** | La operación local es válida por sí sola; el externo se entera después (subir un documento, contabilizar en el ERP, enviar un correo) | Fila de outbox **en la misma transacción** que el cambio de negocio; la entrega el WorkerHost al menos una vez | Sí | **Sí** | `PendingExternalSync` (o `Accepted` si el efecto no es obligatorio) |
| **3 · Híbrida (opt-in)** | El negocio quiere respuesta síncrona, pero una caída del externo no debe obligar a repetir toda la acción | Intento síncrono con timeout; si falla de forma transitoria, estado pendiente + outbox de reserva | Solo en la reserva | Sí (reserva) | `PendingExternalConfirmation` |
| **4 · Resultado desconocido** | No sabemos si el externo procesó la petición (timeout) | **Nunca** reintentar a ciegas una llamada no idempotente: consultar antes de reintentar o revisión manual | Depende | Si es híbrida | `FailedNeedsManualReview` |

Por qué: llamar al externo dentro de la transacción alarga bloqueos y deja la BD inconsistente si el externo responde y luego falla el commit; llamarlo después del commit sin outbox (fire-and-forget) pierde el efecto si el proceso cae. Alternativas descartadas: outbox para **todo** (impone estados pendientes a flujos que el negocio quiere síncronos), saga/gestor de procesos (desproporcionado para 1–2 llamadas por operación) y broker externo (la tabla de outbox + un worker que sondea basta y no añade infraestructura).

> El outbox garantiza **intención duradera y reintentable**, no "exactamente una vez" en el externo. Eso solo existe si el externo deduplica (clave de idempotencia) o si la aplicación consulta antes de reintentar.

### 1.2 ¿Outbox, llamada directa o nada?

| Situación | Elección |
|---|---|
| El externo decide la validez o devuelve un dato necesario para seguir | Llamada directa (cat. 1), fuera de la transacción, con adaptador tipado |
| El externo debe enterarse de un cambio local ya válido; el usuario no tiene que esperar | **Outbox** (cat. 2) |
| Consulta de solo lectura al externo | Llamada directa a través del adaptador; sin outbox |
| No hay sistema externo | Nada: comando normal + `TransactionBehavior` (ver `02-dispatcher-y-pipeline.md`) |
| "Mejor esfuerzo, si falla da igual" | Si de verdad da igual, llamada directa tras el commit con log. Si no da igual (casi siempre), outbox |

### 1.3 ¿Qué comandos deben ser idempotentes? (ADR-0012)

| Clasificación | Cuándo | Comportamiento |
|---|---|---|
| **Online-only** (por defecto) | Necesita estado vivo del servidor y el cliente no reintenta automáticamente | `IdempotencyBehavior` lo **salta** por completo (no es un no-op: no toca la tabla) |
| **Replayable** | El cliente puede reintentar (red inestable, cola offline, agente) **y** repetir haría daño: crea filas, consume de un pool finito (números, folios), dispara un efecto externo, o es una transición terminal (cerrar, finalizar) | Lleva `Idempotency-Key` estable; reserva → ejecuta → finaliza; devuelve `Result<OperationSyncResult>` |
| **Replayable + re-drive de comando** (opt-in) | Un operador debe poder re-ejecutar el comando en el servidor tras una caída | Además implementa `IRedriveEligibleCommand` y guarda una carga útil saneada |

Para el cliente que reintenta: **la misma clave en todos los reintentos** de la misma intención (incluido el reintento manual tras un timeout); una clave nueva solo cuando el usuario empieza otra operación. Si el cliente genera una clave por reintento, la deduplicación del servidor no sirve de nada.

### 1.4 Categoría de resultado → HTTP

| `OperationStatus` | Significado | HTTP | ¿Reintentar? |
|---|---|---|---|
| `Accepted` | Procesado | 200 | No |
| `AlreadyProcessed` | Repetición: se devuelve la respuesta guardada | 200 | No |
| `PendingExternalSync` | Commit local hecho; efecto en el outbox | 200 (o 202) | No |
| `PendingExternalConfirmation` | Commit local en estado pendiente (cat. 3) | 200 (o 202) | No |
| `FailedNeedsManualReview` | Resultado externo desconocido; escalado a operaciones | 200 | No |
| `RejectedConflict` | `expectedState` no coincide (versión o estado) | 409 | Tras refrescar |
| `RejectedValidation` | Entrada inválida, incluida "misma clave con otra carga" | 422 | Solo corrigiendo la entrada |
| `RejectedInvalidState` | Invariante de negocio | 422 | No |
| `RejectedAuthorization` | Sin permiso en el envío o en el replay | 403 | No |
| *(en curso)* | Otra petición con la misma clave se está ejecutando | 409 + `Retry-After` | Sí, más tarde |

Los rechazos deterministas se devuelven como **éxito envuelto** (`Result.Success(new OperationSyncResult(..., Status: RejectedX))`) para que se finalicen y se cacheen; un `Result.Failure` dejaría la reserva abierta. El mapeo es un `switch` exhaustivo que lanza ante un estado nuevo no mapeado (ver `01-arquitectura-y-modulos.md` §errores).

### 1.5 Recuperación de una reserva caducada (`InProgress` con el lease vencido)

| Evidencia duradera para la operación | Decisión | ¿Llamada externa? | ¿Se re-ejecuta el handler? |
|---|---|---|---|
| Existe la **marca de operación procesada** (escrita en la misma transacción que el negocio) | Finalizar con la respuesta exacta de la marca | No | No |
| No hay marca, pero hay un intento **autoritativo (cat. 1)** registrado que no sea "falló sin efecto" | `FailedNeedsManualReview` (cerrado por defecto) | No | No |
| Nada duradero | **Re-ejecutar una vez**, tras ganar una compare-and-swap atómica | Sí (nueva) | Sí, exactamente una vez |

Por qué funciona: la marca y las filas de outbox se guardan en el **mismo `SaveChanges`** que el cambio de negocio. Si no hay marca, ni el negocio ni el outbox llegaron a guardarse, así que re-ejecutar es seguro (salvo llamadas cat. 1, que tienen su propio ledger).

### 1.6 Re-drive de comando vs re-drive de efecto

| Síntoma | Acción | Por qué |
|---|---|---|
| El comando nunca llegó a guardar nada (reserva caducada sin marca) y hay que repetirlo desde el servidor | **Re-drive de comando** (`POST /ops/operations/{key}/redrive`) | Re-ejecuta el comando una vez, bajo la regla de §1.5 |
| El comando se guardó y su mensaje de outbox está **aparcado** (`Parked`) | **Re-drive de efecto** (`POST /ops/outbox/{operationId}/redrive`) | El comando ya hizo su trabajo; solo hay que volver a entregar el efecto. Nunca re-ejecuta el comando |
| Solo hay que anotar o cerrar | `POST /ops/operations/{key}/resolve` | Sin re-ejecución ni re-entrega |

Ambos re-drives exigen un permiso más fuerte que el de consulta (`Ops.ReplayAllowance` frente a `Ops.Triage`), porque en el peor caso repiten un efecto externo.

---

## 2. Reglas y ADRs

| ID | Qué dice | Por qué (alternativas descartadas) | Cómo se hace cumplir |
|---|---|---|---|
| **ADR-0010** | Clasificar llamadas externas (§1.1); adaptador tipado por sistema externo; outbox para efectos posteriores; distinguir completado local de completado externo | Fire-and-forget producía "éxitos locales falsos" que había que corregir a mano en la BD | Revisión de diseño por flujo; tests de arquitectura (§11) |
| **ADR-0012** | Comandos Replayable con clave estable; reserva independiente; finalización coherente con el negocio; replay de la respuesta guardada; revalidar autorización en el replay | Los reintentos de red son rutina; los externos no son idempotentes | `IdempotencyBehavior` + tests de concurrencia |
| **ADR-0015** | El outbox se entrega en un proceso aparte (`Acme.WorkerHost`) sobre la **misma BD**; la API solo encola. Un único worker para todos los módulos; el comportamiento de cada módulo es un handler de mensaje | Reinicio y escalado independientes; los reintentos largos no consumen hilos de la API. Riesgo aceptado: hay que **desplegar el worker que conoce un tipo de mensaje nuevo antes que la API que lo emite** | WorkerHost sin endpoints de negocio; orden de despliegue en el pipeline |
| **R-001** | Una API + un worker sancionado sobre una sola BD | Un segundo servicio con su propia BD rompe la integridad y multiplica la operación | Solo `Acme.Api` y `Acme.WorkerHost` son ejecutables |
| **R-002** | Un escritor por tabla (acceso `ReadWrite` / `InsertOnly` / `ReadOnly` por contexto) | Dos contextos actualizando la misma tabla acoplan esquemas y rompen la atomicidad | Anotación + `TableAccessGuardInterceptor` + `TableOwnershipValidator` (ver `03-persistencia-y-unit-of-work.md` §8) |
| **R-010** | Nada de migraciones al arrancar | Despliegues concurrentes y permisos de DDL en producción | Migraciones en el pipeline; las tareas periódicas toleran tablas aún no creadas |
| **R-011** | No marcar "completado" mientras una reconciliación externa obligatoria esté pendiente o fallida | Éxitos falsos | Estado `ExternalSyncStatus` en la entidad cuando el efecto es obligatorio |
| **R-012** | Efectos posteriores siempre por outbox y adaptador tipado | Fire-and-forget pierde efectos | Test: ningún módulo usa `HttpClient` fuera de sus adaptadores |
| **R-013** | Los comandos Replayable llevan clave estable, se deduplican antes de mutar, y la clave viaja al outbox y al ledger de intentos | El externo deduplica (si puede) con esa clave | `IdempotencyBehavior` antes de `TransactionBehavior`; tests de pipeline |

Las reglas generales se explican en `01-arquitectura-y-modulos.md`; aquí solo su aplicación al outbox.

---

## 3. Diseño de tablas y propiedad (un escritor por tabla)

### 3.1 Decisión: tablas de outbox compartidas, un único dueño `ReadWrite` (el worker) y productores `InsertOnly`

Dos opciones:

- **Tablas de outbox por módulo** (`orders.OutboxMessage`, `docs.OutboxMessage`…). Atomicidad trivial, pero el worker tiene que sondear N tablas, el claim, el health check, la purga y el re-drive se multiplican por módulo, y cada módulo carga con columnas de ciclo de vida que no son suyas.
- **Tablas compartidas en el esquema `outbox`**, con propiedad declarada. **Elegida.**

Cómo se cumple R-002 con una tabla que insertan varios módulos: cada contexto declara su **acceso** a cada tabla (ver `03-persistencia-y-unit-of-work.md` §8):

| Tabla (`outbox.*`) | Contextos de módulo productores (API) | `OutboxOpsDbContext` (API, operaciones) | `OutboxDbContext` (WorkerHost) |
|---|---|---|---|
| `OutboxMessage` | `InsertOnly` | `ReadOnly` | **`ReadWrite`** (dueño: claim, reintentos, parking, requeue, purga) |
| `ProcessedOperation` | `InsertOnly` | `ReadOnly` (evidencia de recuperación) | **`ReadWrite`** (purga) |
| `OutboxAttempt` | — | `ReadOnly` | **`ReadWrite`** |
| `OutboxRedriveRequest` | — | `InsertOnly` (petición del operador) | **`ReadWrite`** (la cierra) |

- `InsertOnly` en el contexto productor permite que la fila se **inserte en el mismo `SaveChanges`** que el agregado (atomicidad), y el `TableAccessGuardInterceptor` impide que ese contexto la modifique o la borre.
- El ciclo de vida (estado, lease, contadores, diagnósticos) tiene **un solo dueño**: `OutboxDbContext`, registrado solo en el WorkerHost. El `TableOwnershipValidator` comprueba en un test que cada tabla tiene como máximo un `ReadWrite` y que toda tabla `InsertOnly` tiene dueño.
- El worker sondea **una** tabla con **un** claim; el health check, la purga y el re-drive son uno solo.

Las configuraciones de entidad son clases `IEntityTypeConfiguration` compartidas con el contexto de diseño de migraciones (`ConfigureSharedInfrastructureSchema()`, ver `03-…` §14). La anotación de acceso se pone **solo en los contextos de runtime**, nunca dentro de la configuración compartida (se filtraría al snapshot de migraciones).

### 3.2 Entidades (`Acme.Shared.Outbox`)

```csharp
namespace Acme.Shared.Outbox;

public enum OutboxMessageStatus
{
    Pending = 0,         // waiting for its first claim
    Claimed = 1,         // leased by a worker until ClaimedUntil
    Succeeded = 2,       // terminal
    RetryScheduled = 3,  // waiting for NextAttemptAt
    Parked = 4,          // needs an operator (see ParkReason)
    Cancelled = 5,       // cancelled by an operator; terminal
}

public enum OutboxParkReason
{
    RetriesExhausted = 0,
    PermanentFailure = 1,
    OutcomeUnknown = 2,
    NoHandler = 3,
    InvalidPayload = 4,
}

public sealed class OutboxMessage
{
    public Guid Id { get; init; } = Guid.CreateVersion7();
    public required string Module { get; init; }          // producing module (ops queries, metrics)
    public required string MessageType { get; init; }     // dispatch discriminator
    public required string Payload { get; init; }         // JSON; references, never blobs or secrets
    public required string OperationId { get; init; }     // stable client key (R-013)
    public required string DedupKey { get; init; }        // "{EffectKey}:{OperationId}", unique
    public required string AggregateType { get; init; }
    public required string AggregateId { get; init; }
    public string? CorrelationId { get; init; }
    public string? TraceParent { get; init; }             // W3C traceparent at enqueue time
    public string? TraceState { get; init; }
    public DateTimeOffset CreatedAt { get; init; }

    public OutboxMessageStatus Status { get; set; } = OutboxMessageStatus.Pending;
    public int AttemptCount { get; set; }                 // incremented on every claim (a crash counts)
    public int MaxAttempts { get; set; }
    public DateTimeOffset NextAttemptAt { get; set; }
    public string? ClaimedBy { get; set; }
    public DateTimeOffset? ClaimedUntil { get; set; }     // lease expiry; reclaimable after it
    public DateTimeOffset? ProcessedAt { get; set; }
    public OutboxParkReason? ParkReason { get; set; }

    // Sanitized diagnostics only (no raw bodies)
    public string? LastErrorCode { get; set; }
    public string? LastErrorMessage { get; set; }
    public string? ExternalReference { get; set; }

    // Operator re-drive audit, separate from AttemptCount
    public int RedriveCount { get; set; }
    public string? LastRedrivenBy { get; set; }
    public DateTimeOffset? LastRedrivenAt { get; set; }
    public string? LastRedriveNote { get; set; }
}

public enum OutboxAttemptOutcome
{
    Pending = 0,        // started; if it lingers (crash), it becomes Unknown
    Succeeded = 1,
    FailedNoEffect = 2, // the external system certainly did not apply it
    Unknown = 3,        // may or may not have been applied (timeout, crash)
    Failed = 4,         // permanent rejection
}

public sealed class OutboxAttempt
{
    public Guid Id { get; init; } = Guid.CreateVersion7();
    public required Guid OutboxMessageId { get; init; }
    public required string OperationId { get; init; }
    public required int AttemptNumber { get; init; }
    public required string WorkerId { get; init; }
    public DateTimeOffset StartedAt { get; init; }
    public DateTimeOffset? FinishedAt { get; set; }
    public OutboxAttemptOutcome Outcome { get; set; } = OutboxAttemptOutcome.Pending;
    public string? Error { get; set; }
}

public enum OutboxRedriveRequestStatus { Pending = 0, Requeued = 1, Skipped = 2 }

public sealed class OutboxRedriveRequest
{
    public Guid Id { get; init; } = Guid.CreateVersion7();
    public required Guid OutboxMessageId { get; init; }
    public required string OperationId { get; init; }
    public required string RequestedBy { get; init; }
    public string? Note { get; init; }
    public DateTimeOffset RequestedAt { get; init; }
    public OutboxRedriveRequestStatus Status { get; set; } = OutboxRedriveRequestStatus.Pending;
    public DateTimeOffset? ProcessedAt { get; set; }
    public string? ResultNote { get; set; }
}

// Written in the SAME SaveChanges as the business change of a replayable command (§8.6).
public sealed class ProcessedOperation
{
    public required string OperationId { get; init; }
    public required string CommandType { get; init; }
    public required string Module { get; init; }
    public required string OutcomeCategory { get; init; }
    public string? ResponseJson { get; init; }   // the replay-safe OperationSyncResult
    public DateTimeOffset CreatedAt { get; init; }
}
```

### 3.3 Configuración EF e índices

```csharp
namespace Acme.Shared.Outbox.EntityFramework;

public static class OutboxSchema
{
    public const string Name = "outbox";
}

public sealed class OutboxMessageConfiguration : IEntityTypeConfiguration<OutboxMessage>
{
    public void Configure(EntityTypeBuilder<OutboxMessage> b)
    {
        b.ToTable("OutboxMessage", OutboxSchema.Name);
        b.HasKey(m => m.Id);
        b.Property(m => m.Module).HasMaxLength(100).IsRequired();
        b.Property(m => m.MessageType).HasMaxLength(200).IsRequired();
        b.Property(m => m.Payload).IsRequired();
        b.Property(m => m.OperationId).HasMaxLength(100).IsRequired();
        b.Property(m => m.DedupKey).HasMaxLength(400).IsRequired();
        b.Property(m => m.AggregateType).HasMaxLength(100).IsRequired();
        b.Property(m => m.AggregateId).HasMaxLength(100).IsRequired();
        b.Property(m => m.CorrelationId).HasMaxLength(100);
        b.Property(m => m.TraceParent).HasMaxLength(64);
        b.Property(m => m.TraceState).HasMaxLength(512);
        // Strings so the claim SQL can filter on literals and ops queries stay readable.
        b.Property(m => m.Status).HasConversion<string>().HasMaxLength(20).IsRequired();
        b.Property(m => m.ParkReason).HasConversion<string>().HasMaxLength(30);
        b.Property(m => m.ClaimedBy).HasMaxLength(200);
        b.Property(m => m.LastErrorCode).HasMaxLength(100);
        b.Property(m => m.LastErrorMessage).HasMaxLength(2000);
        b.Property(m => m.ExternalReference).HasMaxLength(200);
        b.Property(m => m.LastRedrivenBy).HasMaxLength(200);
        b.Property(m => m.LastRedriveNote).HasMaxLength(1000);
        b.Property(m => m.RedriveCount).HasDefaultValue(0);

        // Claim scan: due rows by (Status, NextAttemptAt); ClaimedUntil covers the lease predicate.
        b.HasIndex(m => new { m.Status, m.NextAttemptAt })
            .IncludeProperties(m => m.ClaimedUntil)          // SQL Server; harmless elsewhere with Npgsql 7+
            .HasDatabaseName("IX_OutboxMessage_Claim");
        // Logical dedup: a second enqueue of the same intent loses to this constraint.
        b.HasIndex(m => m.DedupKey).IsUnique().HasDatabaseName("UX_OutboxMessage_DedupKey");
        b.HasIndex(m => m.OperationId).HasDatabaseName("IX_OutboxMessage_OperationId");
    }
}

public sealed class OutboxAttemptConfiguration : IEntityTypeConfiguration<OutboxAttempt>
{
    public void Configure(EntityTypeBuilder<OutboxAttempt> b)
    {
        b.ToTable("OutboxAttempt", OutboxSchema.Name);
        b.HasKey(a => a.Id);
        b.Property(a => a.OperationId).HasMaxLength(100).IsRequired();
        b.Property(a => a.WorkerId).HasMaxLength(200).IsRequired();
        b.Property(a => a.Outcome).HasConversion<string>().HasMaxLength(20).IsRequired();
        b.Property(a => a.Error).HasMaxLength(2000);
        b.HasIndex(a => a.OutboxMessageId);
        b.HasIndex(a => a.OperationId);
    }
}

public sealed class OutboxRedriveRequestConfiguration : IEntityTypeConfiguration<OutboxRedriveRequest>
{
    public void Configure(EntityTypeBuilder<OutboxRedriveRequest> b)
    {
        b.ToTable("OutboxRedriveRequest", OutboxSchema.Name);
        b.HasKey(r => r.Id);
        b.Property(r => r.OperationId).HasMaxLength(100).IsRequired();
        b.Property(r => r.RequestedBy).HasMaxLength(200).IsRequired();
        b.Property(r => r.Note).HasMaxLength(1000);
        b.Property(r => r.ResultNote).HasMaxLength(1000);
        b.Property(r => r.Status).HasConversion<string>().HasMaxLength(20).IsRequired();
        b.HasIndex(r => new { r.Status, r.RequestedAt });
    }
}

public sealed class ProcessedOperationConfiguration : IEntityTypeConfiguration<ProcessedOperation>
{
    public void Configure(EntityTypeBuilder<ProcessedOperation> b)
    {
        b.ToTable("ProcessedOperation", OutboxSchema.Name);
        b.HasKey(p => new { p.OperationId, p.CommandType });
        b.Property(p => p.OperationId).HasMaxLength(100);
        b.Property(p => p.CommandType).HasMaxLength(300);   // Type.FullName
        b.Property(p => p.Module).HasMaxLength(100).IsRequired();
        b.Property(p => p.OutcomeCategory).HasMaxLength(40).IsRequired();
        b.HasIndex(p => p.CreatedAt);
    }
}

public static class OutboxModelBuilderExtensions
{
    // Producer side (module runtime contexts): insert-only enlistment.
    public static ModelBuilder ApplyOutboxProducer(this ModelBuilder modelBuilder)
    {
        modelBuilder.ApplyConfiguration(new OutboxMessageConfiguration());
        modelBuilder.ApplyConfiguration(new ProcessedOperationConfiguration());
        modelBuilder.Entity<OutboxMessage>().HasTableAccess(TableAccess.InsertOnly);
        modelBuilder.Entity<ProcessedOperation>().HasTableAccess(TableAccess.InsertOnly);
        return modelBuilder;
    }

    // Design-time: called from ConfigureSharedInfrastructureSchema() in the migrations context (03 §14).
    public static ModelBuilder ConfigureOutboxSchema(this ModelBuilder modelBuilder)
    {
        modelBuilder.ApplyConfiguration(new OutboxMessageConfiguration());
        modelBuilder.ApplyConfiguration(new OutboxAttemptConfiguration());
        modelBuilder.ApplyConfiguration(new OutboxRedriveRequestConfiguration());
        modelBuilder.ApplyConfiguration(new ProcessedOperationConfiguration());
        return modelBuilder;
    }
}
```

Contextos propios del outbox:

```csharp
// WorkerHost only: the single ReadWrite owner of every outbox table.
public sealed class OutboxDbContext(DbContextOptions<OutboxDbContext> options) : DbContext(options)
{
    public DbSet<OutboxMessage> Messages => Set<OutboxMessage>();
    public DbSet<OutboxAttempt> Attempts => Set<OutboxAttempt>();
    public DbSet<OutboxRedriveRequest> RedriveRequests => Set<OutboxRedriveRequest>();
    public DbSet<ProcessedOperation> ProcessedOperations => Set<ProcessedOperation>();

    protected override void OnModelCreating(ModelBuilder modelBuilder) => modelBuilder.ConfigureOutboxSchema();
}

// Api only: reads evidence, inserts operator re-drive requests, never touches the message lifecycle.
public sealed class OutboxOpsDbContext(DbContextOptions<OutboxOpsDbContext> options) : DbContext(options)
{
    public DbSet<OutboxMessage> Messages => Set<OutboxMessage>();
    public DbSet<OutboxAttempt> Attempts => Set<OutboxAttempt>();
    public DbSet<OutboxRedriveRequest> RedriveRequests => Set<OutboxRedriveRequest>();
    public DbSet<ProcessedOperation> ProcessedOperations => Set<ProcessedOperation>();

    protected override void OnConfiguring(DbContextOptionsBuilder optionsBuilder) =>
        optionsBuilder.UseQueryTrackingBehavior(QueryTrackingBehavior.NoTracking);

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        modelBuilder.ConfigureOutboxSchema();
        modelBuilder.Entity<OutboxMessage>().HasTableAccess(TableAccess.ReadOnly);
        modelBuilder.Entity<OutboxAttempt>().HasTableAccess(TableAccess.ReadOnly);
        modelBuilder.Entity<ProcessedOperation>().HasTableAccess(TableAccess.ReadOnly);
        modelBuilder.Entity<OutboxRedriveRequest>().HasTableAccess(TableAccess.InsertOnly);
    }
}
```

Los dos se registran con `AddWritableDbContext<T>()` de `03-persistencia-y-unit-of-work.md` §10 (reintentos `EnableRetryOnFailure`, timeout de comando, interceptor de auditoría y `TableAccessGuardInterceptor`, igual que cualquier contexto escribible), pero **no** con `AddEfPersistence`: no participan en el commit del `TransactionBehavior`. El `TableAccessGuardInterceptor` actúa en `SaveChanges`; las `ExecuteUpdate/Delete` del worker están permitidas porque `OutboxDbContext` es el dueño (R-002 se revisa en G-02 para esas sentencias, ver `03-…` §8).

---

## 4. Contratos: mensajes, intenciones y resultado sincronizable

Viven en `Acme.Shared.Contracts` (ensamblado hoja, sin referencias), para que tanto el valor de un comando normal como `OperationSyncResult` puedan llevar intenciones.

```csharp
namespace Acme.Shared.Contracts.Outbox;

// Every outbox message contract declares its stable wire name.
public interface IOutboxMessage
{
    static abstract string MessageType { get; }
}

// A post-commit side effect declared as data. EffectKey distinguishes several effects of one operation.
public sealed record OutboxIntent(
    string MessageType,
    string PayloadJson,
    string OperationId,
    string AggregateType,
    string AggregateId,
    string EffectKey)
{
    public static OutboxIntent Create<TMessage>(
        TMessage message, string operationId, string aggregateType, string aggregateId, string? effectKey = null)
        where TMessage : IOutboxMessage
        => new(TMessage.MessageType, JsonSerializer.Serialize(message), operationId,
               aggregateType, aggregateId, effectKey ?? TMessage.MessageType);
}

// Implemented by the success VALUE of a command that produces side effects.
public interface IHasOutboxIntents
{
    IReadOnlyList<OutboxIntent> OutboxIntents { get; }
}
```

```csharp
namespace Acme.Shared.Contracts.Results;

public enum OperationStatus
{
    Accepted = 0, AlreadyProcessed = 1, PendingExternalSync = 2, PendingExternalConfirmation = 3,
    FailedNeedsManualReview = 4, RejectedConflict = 5, RejectedValidation = 6,
    RejectedInvalidState = 7, RejectedAuthorization = 8,
}

// The replay-safe result every replayable command returns. Intents are never persisted.
public sealed record OperationSyncResult(
    string OperationId,
    string CommandType,
    OperationStatus Status,
    string? ServerState,            // minimal snapshot: ids, status, version — no secrets, no PII
    bool Retryable,
    string? ConflictReason,
    string? CorrelationId,
    DateTimeOffset ProcessedAt) : IHasOutboxIntents
{
    [JsonIgnore]
    public IReadOnlyList<OutboxIntent> OutboxIntents { get; init; } = [];
}
```

Así **un solo camino** sirve para comandos normales y replayable: el handler devuelve el valor con sus intenciones y el behavior las encola (§5.3). Ningún handler de comando depende de `IOutboxWriter`.

Ejemplo en `Orders` (comando normal):

```csharp
public sealed record PostOrderToErp(Guid OrderId) : IOutboxMessage
{
    public static string MessageType => "Orders.PostOrderToErp";
}

public sealed record OrderConfirmed(Guid OrderId, string Number) : IHasOutboxIntents
{
    public IReadOnlyList<OutboxIntent> OutboxIntents { get; init; } = [];
}

// inside the handler, after confirming the aggregate
return Result.Success(new OrderConfirmed(order.Id, order.Number)
{
    OutboxIntents =
    [
        OutboxIntent.Create(new PostOrderToErp(order.Id), command.OperationId, nameof(Order), order.Id.ToString()),
    ],
});
```

Si el comando no es replayable y no tiene `OperationId`, usa un id estable propio de la operación (p. ej. `order.Id.ToString()` para "confirmar pedido", que solo ocurre una vez).

---

## 5. Productor: escritor por módulo y `OutboxEnqueueBehavior`

### 5.1 Escritor ligado al contexto del módulo

```csharp
namespace Acme.Shared.Outbox.EntityFramework;

public interface IOutboxWriter
{
    // Enlist only: adds to the module DbContext change tracker (InsertOnly tables). Never saves.
    void Enqueue(OutboxIntent intent);
    void MarkProcessed(string operationId, string commandType, string outcomeCategory, string? responseJson);
}

public sealed class OutboxOptions
{
    public int MaxAttempts { get; set; } = 6;
}

internal sealed class EfOutboxWriter<TContext>(TContext db, string module, OutboxOptions options, TimeProvider clock)
    : IOutboxWriter where TContext : DbContext
{
    public void Enqueue(OutboxIntent intent)
    {
        var now = clock.GetUtcNow();
        db.Set<OutboxMessage>().Add(new OutboxMessage
        {
            Module = module,
            MessageType = intent.MessageType,
            Payload = intent.PayloadJson,
            OperationId = intent.OperationId,
            DedupKey = $"{intent.EffectKey}:{intent.OperationId}",
            AggregateType = intent.AggregateType,
            AggregateId = intent.AggregateId,
            CorrelationId = Activity.Current?.GetBaggageItem("correlation_id"),
            TraceParent = Activity.Current?.Id,
            TraceState = Activity.Current?.TraceStateString,
            CreatedAt = now,
            Status = OutboxMessageStatus.Pending,
            MaxAttempts = options.MaxAttempts,
            NextAttemptAt = now,
        });
    }

    public void MarkProcessed(string operationId, string commandType, string outcomeCategory, string? responseJson) =>
        db.Set<ProcessedOperation>().Add(new ProcessedOperation
        {
            OperationId = operationId,
            CommandType = commandType,
            Module = module,
            OutcomeCategory = outcomeCategory,
            ResponseJson = responseJson,
            CreatedAt = clock.GetUtcNow(),
        });
}
```

### 5.2 Registro: qué contexto escribe el outbox de cada comando

El behavior tiene que encolar en el contexto **del módulo del comando** (si encolara en otro, la fila iría en otro `SaveChanges` y la atomicidad se rompería en silencio). Se resuelve por el **ensamblado del módulo** (un proyecto por módulo, ver `01-arquitectura-y-modulos.md`), con un registro que no depende del orden y rechaza dos contextos para el mismo módulo. El escritor se registra **con clave** (el tipo de contexto); no existe registro sin clave.

```csharp
public sealed class OutboxProducerRegistry
{
    private readonly Dictionary<Assembly, (Type Context, string Module)> _byAssembly = new();

    public void Register(Assembly moduleAssembly, Type contextType, string module)
    {
        if (_byAssembly.TryGetValue(moduleAssembly, out var existing) && existing.Context != contextType)
            throw new InvalidOperationException(
                $"Module '{module}' already enqueues through '{existing.Context.Name}'. A module owns one writing context.");
        _byAssembly[moduleAssembly] = (contextType, module);
    }

    public (Type Context, string Module)? For(Type requestType) =>
        _byAssembly.TryGetValue(requestType.Assembly, out var entry) ? entry : null;
}

public static class OutboxProducerServiceCollectionExtensions
{
    public static IServiceCollection AddOutboxProducer<TContext>(
        this IServiceCollection services, Assembly moduleAssembly, string module)
        where TContext : DbContext
    {
        services.TryAddSingleton(TimeProvider.System);
        services.TryAddSingleton(new OutboxOptions());

        var registry = services.FirstOrDefault(d => d.ServiceType == typeof(OutboxProducerRegistry))
            ?.ImplementationInstance as OutboxProducerRegistry;
        if (registry is null)
        {
            registry = new OutboxProducerRegistry();
            services.AddSingleton(registry);
        }
        registry.Register(moduleAssembly, typeof(TContext), module);

        // Keyed by context type and Scoped: shares THIS request's DbContext → same SaveChanges as the business change.
        services.AddKeyedScoped<IOutboxWriter>(typeof(TContext), (sp, _) => new EfOutboxWriter<TContext>(
            sp.GetRequiredService<TContext>(), module, sp.GetRequiredService<OutboxOptions>(), sp.GetRequiredService<TimeProvider>()));
        return services;
    }
}
```

En `Acme.Api`: `builder.Services.AddOutboxProducer<DocumentArchiveDbContext>(typeof(DocumentArchiveModule).Assembly, "DocumentArchive");`. El contexto del módulo llama a `modelBuilder.ApplyOutboxProducer()` y está registrado con `AddEfPersistence<TContext>()` (ver `03-…` §7).

### 5.3 `OutboxEnqueueBehavior` (el más interno)

Orden del pipeline (etapas `PipelineStage` de `02-dispatcher-y-pipeline.md`, registrado con `AddAcmePipeline(p => … .UseOutboxEnqueue())`): Observability → Validation → Authorization → **Idempotency** → Transaction → **OutboxEnqueue** → handler. Al ser el más interno, corre **después** del handler y **antes** de que el `TransactionBehavior` guarde a través del `IUnitOfWorkCoordinator`, así que lo que enlista entra en el mismo `SaveChangesAsync` que el agregado (el coordinador ve un solo contexto con cambios: el del módulo).

```csharp
namespace Acme.Shared.Application.Behaviors;

public sealed class OutboxEnqueueBehavior<TRequest, TResponse>(
    IServiceProvider services,
    OutboxProducerRegistry? registry = null) : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    private static readonly JsonSerializerOptions ReplayJson = new(JsonSerializerDefaults.Web);

    public async Task<TResponse> HandleAsync(TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        if (request is not IBaseCommand) return await next(ct);

        var response = await next(ct);
        if (response is not Result { IsSuccess: true } success) return response;   // failure: nothing is saved

        var value = ResultValueAccessor.GetValue(success);
        var intents = (value as IHasOutboxIntents)?.OutboxIntents ?? [];
        var replayable = request as IReplayableCommand;
        if (intents.Count == 0 && replayable is null) return response;

        var producer = registry?.For(typeof(TRequest))
            ?? throw new InvalidOperationException(
                $"'{typeof(TRequest).Name}' declares outbox intents or is replayable, but its module has no outbox " +
                "producer. Call AddOutboxProducer<TContext>(moduleAssembly, module).");
        var writer = services.GetRequiredKeyedService<IOutboxWriter>(producer.Context);

        foreach (var intent in intents)
            writer.Enqueue(intent);

        // Replayable: the processed marker is saved with the business change (§8.6).
        if (replayable is not null && value is OperationSyncResult sync)
            writer.MarkProcessed(replayable.OperationId, typeof(TRequest).FullName!, sync.Status.ToString(),
                                 JsonSerializer.Serialize(sync, ReplayJson));

        return response;
    }
}

// Reads Result<T>.Value without per-call reflection.
internal static class ResultValueAccessor
{
    private static readonly ConcurrentDictionary<Type, Func<object, object?>> Cache = new();

    public static object? GetValue(Result result) =>
        Cache.GetOrAdd(result.GetType(), static type =>
        {
            for (var t = type; t is not null; t = t.BaseType)
            {
                if (t.IsGenericType && t.GetGenericTypeDefinition() == typeof(Result<>))
                {
                    var p = Expression.Parameter(typeof(object));
                    var body = Expression.Convert(
                        Expression.Property(Expression.Convert(p, t), nameof(Result<object>.Value)), typeof(object));
                    return Expression.Lambda<Func<object, object?>>(body, p).Compile();
                }
            }
            return static _ => null;
        })(result);
}
```

> Si tu `Result` no tiene la jerarquía `Result<T> : Result`, adapta `ResultValueAccessor` a tu forma (ver `02-…` §Result).

---

## 6. WorkerHost: claim, lease, reintentos, parking, despacho

### 6.1 Store del worker y claim atómico FIFO

```csharp
namespace Acme.Shared.Outbox.EntityFramework;

public sealed record AttemptStart(Guid AttemptId, bool PreviousAttemptOutcomeUnknown);

public sealed class OutboxClaimOptions
{
    public int LeaseSeconds { get; set; } = 300;   // longer than the slowest external call (timeout + margin)
    public string WorkerId { get; set; } = $"{Environment.MachineName}:{Environment.ProcessId}:{Guid.NewGuid():N}";
}

public interface IOutboxStore
{
    Task<IReadOnlyList<OutboxMessage>> ClaimBatchAsync(int batchSize, CancellationToken ct);
    Task<AttemptStart> BeginAttemptAsync(OutboxMessage message, CancellationToken ct);
    Task CompleteAttemptAsync(Guid attemptId, OutboxAttemptOutcome outcome, string? error, CancellationToken ct);
    Task<bool> MarkSucceededAsync(OutboxMessage message, string? externalReference, CancellationToken ct);
    Task<bool> ScheduleRetryAsync(OutboxMessage message, DateTimeOffset nextAttemptAt, string? errorCode, CancellationToken ct);
    Task<bool> ParkAsync(OutboxMessage message, OutboxParkReason reason, string? errorCode, CancellationToken ct);
    Task<bool> RequeueParkedAsync(Guid messageId, string requestedBy, string? note, CancellationToken ct);
}
```

El claim es **una sola sentencia** que elige y marca. Selecciona filas `Pending`/`RetryScheduled` vencidas **o** filas `Claimed` cuyo lease (`ClaimedUntil`) caducó (worker caído o parado a mitad de lote). Incrementa `AttemptCount` al reclamar, para que un mensaje que tumba el proceso acabe aparcado en vez de reintentarse para siempre.

**SQL Server** (`UPDLOCK, READPAST, ROWLOCK`: bloquea las filas que toma y salta las que otro worker tiene bloqueadas; `UPDATE TOP … ORDER BY` no existe, de ahí el CTE):

```sql
WITH due AS (
    SELECT TOP (@batch) *
    FROM [outbox].[OutboxMessage] WITH (UPDLOCK, READPAST, ROWLOCK)
    WHERE (Status IN ('Pending', 'RetryScheduled') AND NextAttemptAt <= SYSDATETIMEOFFSET())
       OR (Status = 'Claimed' AND ClaimedUntil < SYSDATETIMEOFFSET())
    ORDER BY NextAttemptAt
)
UPDATE due
SET Status = 'Claimed',
    ClaimedBy = @worker,
    ClaimedUntil = DATEADD(SECOND, @lease, SYSDATETIMEOFFSET()),
    AttemptCount = AttemptCount + 1
OUTPUT INSERTED.*;
```

**PostgreSQL** (`FOR UPDATE SKIP LOCKED`; nombres de columna por defecto de EF entre comillas):

```sql
WITH due AS (
    SELECT "Id"
    FROM outbox."OutboxMessage"
    WHERE ("Status" IN ('Pending', 'RetryScheduled') AND "NextAttemptAt" <= now())
       OR ("Status" = 'Claimed' AND "ClaimedUntil" < now())
    ORDER BY "NextAttemptAt"
    LIMIT @batch
    FOR UPDATE SKIP LOCKED
)
UPDATE outbox."OutboxMessage" AS m
SET "Status" = 'Claimed',
    "ClaimedBy" = @worker,
    "ClaimedUntil" = now() + make_interval(secs => @lease),
    "AttemptCount" = m."AttemptCount" + 1
FROM due
WHERE m."Id" = due."Id"
RETURNING m.*;
```

Implementación (SQL Server; para PostgreSQL cambia solo la cadena SQL y `NpgsqlParameter`):

```csharp
internal sealed class EfOutboxStore(OutboxDbContext db, OutboxClaimOptions claim, TimeProvider clock) : IOutboxStore
{
    private const string ClaimSql = """
        WITH due AS (
            SELECT TOP (@batch) * FROM [outbox].[OutboxMessage] WITH (UPDLOCK, READPAST, ROWLOCK)
            WHERE (Status IN ('Pending', 'RetryScheduled') AND NextAttemptAt <= SYSDATETIMEOFFSET())
               OR (Status = 'Claimed' AND ClaimedUntil < SYSDATETIMEOFFSET())
            ORDER BY NextAttemptAt)
        UPDATE due SET Status = 'Claimed', ClaimedBy = @worker,
            ClaimedUntil = DATEADD(SECOND, @lease, SYSDATETIMEOFFSET()), AttemptCount = AttemptCount + 1
        OUTPUT INSERTED.*;
        """;

    public async Task<IReadOnlyList<OutboxMessage>> ClaimBatchAsync(int batchSize, CancellationToken ct)
    {
        if (batchSize <= 0) return [];
        return await db.Messages
            .FromSqlRaw(ClaimSql,
                new SqlParameter("@batch", batchSize),
                new SqlParameter("@worker", claim.WorkerId),
                new SqlParameter("@lease", claim.LeaseSeconds))
            .AsNoTracking()
            .ToListAsync(ct);   // never compose further operators on non-composable SQL
    }

    public async Task<AttemptStart> BeginAttemptAsync(OutboxMessage message, CancellationToken ct)
    {
        // A Pending attempt left by a crashed worker becomes Unknown: we cannot know if the call happened.
        var orphaned = await db.Attempts
            .Where(a => a.OutboxMessageId == message.Id && a.Outcome == OutboxAttemptOutcome.Pending)
            .ExecuteUpdateAsync(s => s.SetProperty(a => a.Outcome, OutboxAttemptOutcome.Unknown), ct);

        var lastOutcome = await db.Attempts.AsNoTracking()
            .Where(a => a.OutboxMessageId == message.Id)
            .OrderByDescending(a => a.AttemptNumber)
            .Select(a => (OutboxAttemptOutcome?)a.Outcome)
            .FirstOrDefaultAsync(ct);

        var attempt = new OutboxAttempt
        {
            OutboxMessageId = message.Id, OperationId = message.OperationId,
            AttemptNumber = message.AttemptCount, WorkerId = claim.WorkerId, StartedAt = clock.GetUtcNow(),
        };
        db.Attempts.Add(attempt);
        await db.SaveChangesAsync(ct);     // committed BEFORE the external call: durable evidence
        db.ChangeTracker.Clear();
        return new AttemptStart(attempt.Id, orphaned > 0 || lastOutcome == OutboxAttemptOutcome.Unknown);
    }

    public Task CompleteAttemptAsync(Guid attemptId, OutboxAttemptOutcome outcome, string? error, CancellationToken ct) =>
        db.Attempts.Where(a => a.Id == attemptId).ExecuteUpdateAsync(s => s
            .SetProperty(a => a.Outcome, outcome)
            .SetProperty(a => a.Error, error)
            .SetProperty(a => a.FinishedAt, clock.GetUtcNow()), ct);

    // Every lifecycle transition is guarded by lease ownership: if another worker reclaimed it, 0 rows change.
    private IQueryable<OutboxMessage> Owned(OutboxMessage m) =>
        db.Messages.Where(x => x.Id == m.Id && x.Status == OutboxMessageStatus.Claimed && x.ClaimedBy == claim.WorkerId);

    public async Task<bool> MarkSucceededAsync(OutboxMessage m, string? externalReference, CancellationToken ct) =>
        await Owned(m).ExecuteUpdateAsync(s => s
            .SetProperty(x => x.Status, OutboxMessageStatus.Succeeded)
            .SetProperty(x => x.ProcessedAt, clock.GetUtcNow())
            .SetProperty(x => x.ExternalReference, externalReference)
            .SetProperty(x => x.ClaimedBy, (string?)null)
            .SetProperty(x => x.ClaimedUntil, (DateTimeOffset?)null), ct) == 1;

    public async Task<bool> ScheduleRetryAsync(OutboxMessage m, DateTimeOffset nextAttemptAt, string? errorCode, CancellationToken ct) =>
        await Owned(m).ExecuteUpdateAsync(s => s
            .SetProperty(x => x.Status, OutboxMessageStatus.RetryScheduled)
            .SetProperty(x => x.NextAttemptAt, nextAttemptAt)
            .SetProperty(x => x.LastErrorCode, errorCode)
            .SetProperty(x => x.ClaimedBy, (string?)null)
            .SetProperty(x => x.ClaimedUntil, (DateTimeOffset?)null), ct) == 1;

    public async Task<bool> ParkAsync(OutboxMessage m, OutboxParkReason reason, string? errorCode, CancellationToken ct) =>
        await Owned(m).ExecuteUpdateAsync(s => s
            .SetProperty(x => x.Status, OutboxMessageStatus.Parked)
            .SetProperty(x => x.ParkReason, reason)
            .SetProperty(x => x.LastErrorCode, errorCode)
            .SetProperty(x => x.ProcessedAt, clock.GetUtcNow())
            .SetProperty(x => x.ClaimedBy, (string?)null)
            .SetProperty(x => x.ClaimedUntil, (DateTimeOffset?)null), ct) == 1;

    public async Task<bool> RequeueParkedAsync(Guid messageId, string requestedBy, string? note, CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        // Conditional single statement: only a Parked message moves; Succeeded/Cancelled/in-flight are untouched.
        return await db.Messages
            .Where(x => x.Id == messageId && x.Status == OutboxMessageStatus.Parked)
            .ExecuteUpdateAsync(s => s
                .SetProperty(x => x.Status, OutboxMessageStatus.Pending)
                .SetProperty(x => x.NextAttemptAt, now)
                .SetProperty(x => x.AttemptCount, 0)
                .SetProperty(x => x.ParkReason, (OutboxParkReason?)null)
                .SetProperty(x => x.ProcessedAt, (DateTimeOffset?)null)
                .SetProperty(x => x.RedriveCount, x => x.RedriveCount + 1)
                .SetProperty(x => x.LastRedrivenBy, requestedBy)
                .SetProperty(x => x.LastRedrivenAt, now)
                .SetProperty(x => x.LastRedriveNote, note), ct) == 1;
    }
}
```

### 6.2 Contrato del handler de mensajes

```csharp
namespace Acme.Shared.Outbox;

public enum OutboxHandlingOutcome { Done = 0, Retry = 1, Unknown = 2, Park = 3 }

public sealed record OutboxHandlingResult(OutboxHandlingOutcome Outcome, string? Reason = null, string? ExternalReference = null)
{
    // The effect is applied (or was already applied: app-level dedup).
    public static OutboxHandlingResult Done(string? externalReference = null) => new(OutboxHandlingOutcome.Done, null, externalReference);
    // Transient failure where the external system CERTAINLY did not apply it (connection refused, 503/429).
    public static OutboxHandlingResult Retry(string reason) => new(OutboxHandlingOutcome.Retry, reason);
    // The external system MAY have applied it (timeout). Retried, but the next attempt must reconcile first.
    public static OutboxHandlingResult Unknown(string reason) => new(OutboxHandlingOutcome.Unknown, reason);
    // Will not fix itself: business rejection, invalid or missing data. Goes to an operator.
    public static OutboxHandlingResult Park(string reason) => new(OutboxHandlingOutcome.Park, reason);
}

public interface IOutboxMessageHandler<in TMessage> where TMessage : IOutboxMessage
{
    // Must be idempotent (at-least-once). Must NOT write outbox state: it returns a result and the processor applies it.
    // Business writes go through the module's keyed IUnitOfWork.SaveChangesAsync (see 03 / 07 §9).
    Task<OutboxHandlingResult> HandleAsync(TMessage message, CancellationToken ct);
}

// Per-delivery facts, injectable (Scoped) into handlers.
public interface IOutboxDeliveryContext
{
    Guid MessageId { get; }
    string OperationId { get; }
    string DedupKey { get; }                     // stable across retries and re-drives: send it to the external system
    int AttemptNumber { get; }
    bool PreviousAttemptOutcomeUnknown { get; }  // true → query the external system before calling again
}

public sealed class OutboxDeliveryContext : IOutboxDeliveryContext
{
    public Guid MessageId { get; set; }
    public string OperationId { get; set; } = "";
    public string DedupKey { get; set; } = "";
    public int AttemptNumber { get; set; }
    public bool PreviousAttemptOutcomeUnknown { get; set; }
}
```

### 6.3 Registro y despacho por tipo de mensaje

Diccionario construido al arrancar (sin reflexión por mensaje). Un tipo sin handler **no se descarta**: se aparca con `NoHandler`.

```csharp
public sealed record OutboxHandlerRegistration(
    string MessageType,
    Func<IServiceProvider, string, CancellationToken, Task<OutboxHandlingResult>> Invoke);

public sealed class OutboxHandlerRegistry
{
    private readonly Dictionary<string, OutboxHandlerRegistration> _byType = new(StringComparer.Ordinal);

    public OutboxHandlerRegistry(IEnumerable<OutboxHandlerRegistration> registrations)
    {
        foreach (var r in registrations)
            if (!_byType.TryAdd(r.MessageType, r))
                throw new InvalidOperationException($"Two outbox handlers registered for '{r.MessageType}'.");
    }

    public OutboxHandlerRegistration? Find(string messageType) => _byType.GetValueOrDefault(messageType);
}

public sealed class OutboxPayloadException(string message, Exception? inner = null) : Exception(message, inner);

public static class OutboxHandlerServiceCollectionExtensions
{
    public static IServiceCollection AddOutboxHandler<TMessage, THandler>(this IServiceCollection services)
        where TMessage : IOutboxMessage
        where THandler : class, IOutboxMessageHandler<TMessage>
    {
        services.AddScoped<IOutboxMessageHandler<TMessage>, THandler>();
        services.AddSingleton(new OutboxHandlerRegistration(TMessage.MessageType, static async (sp, json, ct) =>
        {
            TMessage message;
            try
            {
                message = JsonSerializer.Deserialize<TMessage>(json)
                    ?? throw new OutboxPayloadException($"Empty payload for '{TMessage.MessageType}'.");
            }
            catch (JsonException ex)
            {
                throw new OutboxPayloadException($"Invalid payload for '{TMessage.MessageType}'.", ex);
            }
            return await sp.GetRequiredService<IOutboxMessageHandler<TMessage>>().HandleAsync(message, ct);
        }));
        services.TryAddSingleton<OutboxHandlerRegistry>();
        services.TryAddScoped<OutboxDeliveryContext>();
        services.TryAddScoped<IOutboxDeliveryContext>(sp => sp.GetRequiredService<OutboxDeliveryContext>());
        return services;
    }
}
```

### 6.4 Backoff exponencial con jitter

```csharp
public sealed class OutboxRetryOptions
{
    public TimeSpan BaseDelay { get; set; } = TimeSpan.FromSeconds(15);
    public TimeSpan MaxDelay { get; set; } = TimeSpan.FromMinutes(30);
}

public static class OutboxBackoff
{
    // "Equal jitter": half of the exponential ceiling is fixed, the other half random.
    // Avoids synchronized retry storms when an external system comes back.
    public static TimeSpan Compute(int attemptNumber, OutboxRetryOptions o, Random random)
    {
        var exponent = Math.Clamp(attemptNumber - 1, 0, 20);
        var ceiling = Math.Min(o.BaseDelay.TotalMilliseconds * Math.Pow(2, exponent), o.MaxDelay.TotalMilliseconds);
        var half = ceiling / 2;
        return TimeSpan.FromMilliseconds(half + random.NextDouble() * half);
    }
}
```

Con base 15 s y 6 intentos: ~8–15 s, 15–30 s, 30–60 s, 1–2 min, 2–4 min y después se aparca. Si un tipo de mensaje necesita otra política, añade `MaxAttempts` a la intención; no hace falta en el primer módulo.

### 6.5 Procesador (núcleo sin dependencias de hosting)

```csharp
public sealed class OutboxProcessor(
    IServiceScopeFactory scopes,
    OutboxHandlerRegistry registry,
    OutboxRetryOptions retry,
    TimeProvider clock,
    ILogger<OutboxProcessor> logger)
{
    public static readonly ActivitySource Source = new("Acme.WorkerHost.Outbox");

    // Returns how many messages were claimed (the host keeps draining while it is > 0).
    public async Task<int> ProcessBatchAsync(int batchSize, CancellationToken ct)
    {
        await using var batchScope = scopes.CreateAsyncScope();
        var store = batchScope.ServiceProvider.GetRequiredService<IOutboxStore>();
        var batch = await store.ClaimBatchAsync(batchSize, ct);

        foreach (var message in batch)
        {
            ct.ThrowIfCancellationRequested();
            try { await DispatchAsync(store, message, ct); }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                // A lifecycle write failed: the lease expires and the message is reclaimed. Keep going.
                logger.LogError(ex, "Outbox dispatch failed for {MessageId}", message.Id);
            }
        }
        return batch.Count;
    }

    private async Task DispatchAsync(IOutboxStore store, OutboxMessage message, CancellationToken ct)
    {
        using var activity = StartActivity(message);

        var registration = registry.Find(message.MessageType);
        if (registration is null)
        {
            await store.ParkAsync(message, OutboxParkReason.NoHandler, "no_handler", ct);
            return;
        }

        var start = await store.BeginAttemptAsync(message, ct);

        OutboxHandlingResult result;
        await using (var messageScope = scopes.CreateAsyncScope())   // fresh DbContexts per message
        {
            var delivery = messageScope.ServiceProvider.GetRequiredService<OutboxDeliveryContext>();
            delivery.MessageId = message.Id;
            delivery.OperationId = message.OperationId;
            delivery.DedupKey = message.DedupKey;
            delivery.AttemptNumber = message.AttemptCount;
            delivery.PreviousAttemptOutcomeUnknown = start.PreviousAttemptOutcomeUnknown;

            try
            {
                result = await registration.Invoke(messageScope.ServiceProvider, message.Payload, ct);
            }
            catch (OutboxPayloadException ex)
            {
                await store.CompleteAttemptAsync(start.AttemptId, OutboxAttemptOutcome.Failed, "invalid_payload", ct);
                await store.ParkAsync(message, OutboxParkReason.InvalidPayload, ex.Message, ct);
                return;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;   // shutdown: the attempt stays Pending (→ Unknown), the lease expires, the message is reclaimed
            }
            catch (Exception ex)
            {
                // Unexpected exception: we cannot prove the external call did not happen.
                result = OutboxHandlingResult.Unknown(ex.GetType().Name);
            }
        }

        await store.CompleteAttemptAsync(start.AttemptId, ToAttemptOutcome(result.Outcome), result.Reason, ct);
        activity?.SetTag("outbox.outcome", result.Outcome.ToString());

        switch (result.Outcome)
        {
            case OutboxHandlingOutcome.Done:
                await store.MarkSucceededAsync(message, result.ExternalReference, ct);
                break;
            case OutboxHandlingOutcome.Retry or OutboxHandlingOutcome.Unknown when message.AttemptCount >= message.MaxAttempts:
                await store.ParkAsync(message,
                    result.Outcome == OutboxHandlingOutcome.Unknown ? OutboxParkReason.OutcomeUnknown : OutboxParkReason.RetriesExhausted,
                    result.Reason, ct);
                break;
            case OutboxHandlingOutcome.Retry or OutboxHandlingOutcome.Unknown:
                var next = clock.GetUtcNow() + OutboxBackoff.Compute(message.AttemptCount, retry, Random.Shared);
                await store.ScheduleRetryAsync(message, next, result.Reason, ct);
                break;
            case OutboxHandlingOutcome.Park:
                await store.ParkAsync(message, OutboxParkReason.PermanentFailure, result.Reason, ct);
                break;
            default:
                throw new InvalidOperationException($"Unmapped outbox outcome '{result.Outcome}'.");
        }
    }

    private static OutboxAttemptOutcome ToAttemptOutcome(OutboxHandlingOutcome o) => o switch
    {
        OutboxHandlingOutcome.Done => OutboxAttemptOutcome.Succeeded,
        OutboxHandlingOutcome.Retry => OutboxAttemptOutcome.FailedNoEffect,
        OutboxHandlingOutcome.Unknown => OutboxAttemptOutcome.Unknown,
        OutboxHandlingOutcome.Park => OutboxAttemptOutcome.Failed,
        _ => throw new InvalidOperationException($"Unmapped outbox outcome '{o}'."),
    };

    // Restores the originating request as parent span so worker traces stitch to the API trace.
    private static Activity? StartActivity(OutboxMessage m)
    {
        ActivityContext.TryParse(m.TraceParent, m.TraceState, out var parent);
        var activity = Source.StartActivity($"outbox.process {m.MessageType}", ActivityKind.Consumer, parent);
        activity?.SetTag("app.operation_id", m.OperationId);
        activity?.SetTag("app.module", m.Module);
        activity?.SetTag("outbox.message_type", m.MessageType);
        activity?.SetTag("outbox.attempt", m.AttemptCount);
        if (m.CorrelationId is not null) activity?.SetTag("app.correlation_id", m.CorrelationId);
        return activity;
    }
}
```

### 6.6 Llamadas externas no idempotentes y timeouts

Un timeout no significa "falló": el externo puede haberlo aplicado. Reglas para el handler:

1. **Si el externo acepta una clave de idempotencia**, envía siempre `IOutboxDeliveryContext.DedupKey` (estable entre reintentos y re-drives). Entonces un timeout se puede devolver como `Retry`.
2. **Si no la acepta pero se puede consultar** (buscar por una referencia que tú pones, p. ej. un metadato `ExternalKey = DedupKey`), devuelve `Unknown` en el timeout y, en el siguiente intento, cuando `PreviousAttemptOutcomeUnknown` es `true`, **consulta antes de volver a llamar**: si ya existe, guárdalo como hecho y devuelve `Done`.
3. **Si no hay ni clave ni consulta**, devuelve `Park("outcome_unknown")` en el timeout: decide una persona.
4. Además, **deduplicación local**: si tu propio estado ya dice "confirmado" (guardaste la referencia externa), devuelve `Done` sin llamar.

Queda una ventana inherente de "al menos una vez": el externo confirma y el proceso cae antes de guardar la confirmación local. Las reglas 1–2 la cierran; la 4 sola no.

No pongas reintentos de Polly en el `HttpClient` de un adaptador que entrega el outbox: serían intentos invisibles para el ledger y duplicarían el backoff. Sí un timeout acotado.

### 6.7 Host del worker (`Acme.WorkerHost`)

```csharp
public sealed class OutboxWorkerOptions
{
    public const string Section = "OutboxWorker";
    public bool Enabled { get; set; } = true;
    public int PollingIntervalMs { get; set; } = 5000;
    public int BatchSize { get; set; } = 20;
    public int MaxBatchesPerCycle { get; set; } = 10;
    public int LeaseSeconds { get; set; } = 300;
    public int StallAlertSeconds { get; set; } = 300;
    public int ParkedAlertThreshold { get; set; } = 50;
}

public sealed class OutboxWorkerHealthState
{
    private long _lastCycleTicks;
    public DateTimeOffset? LastCycleAt =>
        Interlocked.Read(ref _lastCycleTicks) is var t and > 0 ? new DateTimeOffset(t, TimeSpan.Zero) : null;
    public void RecordCycle(DateTimeOffset at) => Interlocked.Exchange(ref _lastCycleTicks, at.UtcTicks);
}

public sealed class OutboxWorker(
    OutboxProcessor processor,
    OutboxRedriveProcessor redrive,
    OutboxWorkerOptions options,
    OutboxWorkerHealthState health,
    TimeProvider clock,
    ILogger<OutboxWorker> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var delay = TimeSpan.FromMilliseconds(Math.Max(100, options.PollingIntervalMs));
        while (!stoppingToken.IsCancellationRequested)
        {
            if (options.Enabled)
            {
                try
                {
                    // Operator re-drive first, isolated: it must never block delivery.
                    try { await redrive.ProcessAsync(options.BatchSize, stoppingToken); }
                    catch (Exception ex) when (ex is not OperationCanceledException)
                    { logger.LogError(ex, "Re-drive step failed; continuing with delivery"); }

                    // Drain: keep claiming while batches come back full, up to a bound.
                    for (var i = 0; i < options.MaxBatchesPerCycle; i++)
                        if (await processor.ProcessBatchAsync(options.BatchSize, stoppingToken) < options.BatchSize) break;

                    health.RecordCycle(clock.GetUtcNow());
                }
                catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { break; }
                catch (Exception ex) { logger.LogError(ex, "Outbox cycle failed; the next cycle retries"); }
            }

            try { await Task.Delay(delay, clock, stoppingToken); }
            catch (OperationCanceledException) { break; }
        }
    }
}
```

### 6.8 Health check que no confunde backoff con atasco

"Atascado" = hay mensajes **vencidos** (`NextAttemptAt <= now`) que llevan vencidos más que la ventana de alerta, o leases caducados sin reclamar, o el bucle no ha dado una vuelta reciente. Un mensaje esperando su backoff **no** cuenta.

```csharp
public sealed class OutboxHealthCheck(
    IServiceScopeFactory scopes, OutboxWorkerHealthState state, OutboxWorkerOptions options, TimeProvider clock) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken ct = default)
    {
        var now = clock.GetUtcNow();
        var stall = TimeSpan.FromSeconds(Math.Max(1, options.StallAlertSeconds));
        var dueBefore = now - stall;

        await using var scope = scopes.CreateAsyncScope();
        var q = scope.ServiceProvider.GetRequiredService<OutboxDbContext>().Messages.AsNoTracking();
        var overdue = await q.CountAsync(m =>
            (m.Status == OutboxMessageStatus.Pending || m.Status == OutboxMessageStatus.RetryScheduled)
            && m.NextAttemptAt <= dueBefore, ct);                       // due for longer than the window
        var expiredLeases = await q.CountAsync(m => m.Status == OutboxMessageStatus.Claimed && m.ClaimedUntil < dueBefore, ct);
        var parked = await q.CountAsync(m => m.Status == OutboxMessageStatus.Parked, ct);

        var data = new Dictionary<string, object>
        {
            ["overdue"] = overdue, ["expiredLeases"] = expiredLeases, ["parked"] = parked,
            ["lastCycleAt"] = state.LastCycleAt?.ToString("o") ?? "never",
        };

        var loopStale = state.LastCycleAt is not { } last
            || now - last > TimeSpan.FromMilliseconds(options.PollingIntervalMs * 3) + stall;
        if (options.Enabled && (loopStale || overdue > 0 || expiredLeases > 0))
            return HealthCheckResult.Unhealthy("Outbox stalled", data: data);
        if (parked > options.ParkedAlertThreshold)
            return HealthCheckResult.Degraded($"{parked} parked outbox messages", data: data);
        return HealthCheckResult.Healthy("Outbox healthy", data);
    }
}
```

Composición en el WorkerHost (el `Program.cs` completo está en `05-modulo-de-ejemplo-y-composicion.md`):

```csharp
var workerOptions = builder.Configuration.GetSection(OutboxWorkerOptions.Section).Get<OutboxWorkerOptions>() ?? new();
builder.Services.AddSingleton(workerOptions);
builder.Services.AddSingleton(new OutboxClaimOptions { LeaseSeconds = workerOptions.LeaseSeconds });
builder.Services.AddSingleton(new OutboxRetryOptions());
builder.Services.AddSingleton(TimeProvider.System);

builder.Services.AddWritableDbContext<OutboxDbContext>();          // 03 §10: retries + guard interceptor
builder.Services.AddScoped<IOutboxStore, EfOutboxStore>();
builder.Services.AddIdempotency();                                 // retention purge only (§9)

builder.Services.AddSingleton<OutboxProcessor>();
builder.Services.AddSingleton<OutboxRedriveProcessor>();
builder.Services.AddSingleton<OutboxWorkerHealthState>();
builder.Services.AddHostedService<OutboxWorker>();
builder.Services.AddHostedService<RetentionPurgeWorker>();          // §9, separate and fault-isolated

builder.Services.AddDocumentArchiveWorker();                         // module: context, adapter, handlers (§10.5)

builder.Services.AddHealthChecks().AddCheck<OutboxHealthCheck>("outbox", tags: ["ready"]);
builder.Services.AddOpenTelemetry().WithTracing(t => t.AddSource(OutboxProcessor.Source.Name));
```

El worker **no** registra productores (la API es la única que encola) y **no** aplica migraciones al arrancar (R-010). Para que `EnableRetryOnFailure` no choque con el `SaveChanges` del ledger no hace falta nada: cada operación del store es una sola sentencia o un solo `SaveChanges`.

---

## 7. Re-drive de efectos por operadores

Flujo: el operador llama al endpoint → la API inserta una `OutboxRedriveRequest` (auditoría: quién, cuándo, nota) con `OutboxOpsDbContext` (`InsertOnly`) y devuelve 202 → el worker, al principio de cada ciclo, procesa las peticiones pendientes con el requeue condicional (§6.1) → el mensaje vuelve a `Pending` con `AttemptCount = 0`, conserva `DedupKey` y `OperationId`, y suma `RedriveCount`.

Por qué una tabla de peticiones y no un `UPDATE` desde la API: la API no tiene acceso de escritura al ciclo de vida (R-002: el dueño es el worker), queda un rastro auditable aunque no se pueda re-encolar, y el resultado (`Requeued`/`Skipped`) queda escrito.

```csharp
// API side
public enum EffectRedriveOutcome { NotFound = 0, NotParked = 1, Recorded = 2 }

public sealed class OutboxOperationsService(OutboxOpsDbContext db, TimeProvider clock)
{
    public async Task<EffectRedriveOutcome> RequestRedriveAsync(string operationId, string requestedBy, string? note, CancellationToken ct)
    {
        var messages = await db.Messages
            .Where(m => m.OperationId == operationId)
            .Select(m => new { m.Id, m.Status })
            .ToListAsync(ct);
        if (messages.Count == 0) return EffectRedriveOutcome.NotFound;

        var parked = messages.Where(m => m.Status == OutboxMessageStatus.Parked).ToList();
        if (parked.Count == 0) return EffectRedriveOutcome.NotParked;

        var now = clock.GetUtcNow();
        foreach (var m in parked)
            db.RedriveRequests.Add(new OutboxRedriveRequest
            {
                OutboxMessageId = m.Id, OperationId = operationId,
                RequestedBy = requestedBy, Note = note, RequestedAt = now,
            });
        await db.SaveChangesAsync(ct);   // InsertOnly: the guard interceptor allows inserts only
        return EffectRedriveOutcome.Recorded;
    }
}

public static class OutboxOpsEndpoints
{
    public sealed record RedriveBody(string? Note);

    public static IEndpointRouteBuilder MapOutboxOpsEndpoints(this IEndpointRouteBuilder app)
    {
        app.MapPost("/ops/outbox/{operationId}/redrive", async (
                string operationId, RedriveBody body, OutboxOperationsService service,
                ICurrentUser user, CancellationToken ct) =>
                await service.RequestRedriveAsync(operationId, user.UserId, body.Note, ct) switch
                {
                    EffectRedriveOutcome.Recorded => Results.Accepted(value: new { operationId, status = "redrive_requested" }),
                    EffectRedriveOutcome.NotParked => Results.Problem(statusCode: StatusCodes.Status409Conflict,
                        title: "No parked side effect to re-drive"),
                    _ => Results.Problem(statusCode: StatusCodes.Status404NotFound, title: "No side effect for this operation"),
                })
            .RequireAuthorization("Ops.ReplayAllowance")   // stronger than "Ops.Triage"
            .WithTags("Operations");

        app.MapGet("/ops/outbox/{operationId}", async (string operationId, OutboxOpsDbContext db, CancellationToken ct) =>
                Results.Ok(await db.Messages.Where(m => m.OperationId == operationId)
                    .Select(m => new
                    {
                        m.Id, m.Module, m.MessageType, Status = m.Status.ToString(), ParkReason = m.ParkReason.ToString(),
                        m.AttemptCount, m.NextAttemptAt, m.LastErrorCode, m.ExternalReference,
                        m.RedriveCount, m.LastRedrivenBy, m.LastRedrivenAt,
                    }).ToListAsync(ct)))
            .RequireAuthorization("Ops.Triage")
            .WithTags("Operations");
        return app;
    }
}
```

```csharp
// Worker side (OutboxDbContext is the owner)
public sealed class OutboxRedriveProcessor(IServiceScopeFactory scopes, TimeProvider clock, ILogger<OutboxRedriveProcessor> logger)
{
    public async Task ProcessAsync(int batchSize, CancellationToken ct)
    {
        await using var scope = scopes.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<OutboxDbContext>();
        var store = scope.ServiceProvider.GetRequiredService<IOutboxStore>();

        var pending = await db.RedriveRequests.AsNoTracking()
            .Where(r => r.Status == OutboxRedriveRequestStatus.Pending)
            .OrderBy(r => r.RequestedAt).Take(batchSize).ToListAsync(ct);

        foreach (var request in pending)
        {
            string note;
            OutboxRedriveRequestStatus status;
            try
            {
                // The requeue is a conditional UPDATE: processing a request twice is harmless.
                var requeued = await store.RequeueParkedAsync(request.OutboxMessageId, request.RequestedBy, request.Note, ct);
                (status, note) = requeued
                    ? (OutboxRedriveRequestStatus.Requeued, "Requeued for re-delivery.")
                    : (OutboxRedriveRequestStatus.Skipped, "Message was not parked.");
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                logger.LogError(ex, "Re-drive request {RequestId} failed", request.Id);
                (status, note) = (OutboxRedriveRequestStatus.Skipped, $"Failed: {ex.GetType().Name}");
            }

            // Conditional close: with several workers only one closes each request.
            await db.RedriveRequests
                .Where(r => r.Id == request.Id && r.Status == OutboxRedriveRequestStatus.Pending)
                .ExecuteUpdateAsync(s => s
                    .SetProperty(r => r.Status, status)
                    .SetProperty(r => r.ProcessedAt, clock.GetUtcNow())
                    .SetProperty(r => r.ResultNote, note), ct);
        }
    }
}
```

El re-drive de efecto es **solo manual**: los mensajes que agotan reintentos se quedan aparcados hasta que alguien decide. Composición en la API: `AddWritableDbContext<OutboxOpsDbContext>()`, `AddScoped<OutboxOperationsService>()`, `app.MapOutboxOpsEndpoints()`.

---

## 8. Idempotencia y replay

### 8.1 Cabecera `Idempotency-Key`

El cliente manda la clave en la cabecera `Idempotency-Key`. El endpoint la valida y la pone en el comando como `OperationId`. El cuerpo no la repite.

```csharp
namespace Acme.Shared.Api.Idempotency;

public static class IdempotencyKeyHeader
{
    public const string Name = "Idempotency-Key";

    // Opaque, 8–100 URL-safe chars. A UUIDv7 is the recommended client choice.
    public static bool IsValid(string? key) =>
        key is { Length: >= 8 and <= 100 } && key.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or ':');

    public static IResult Missing() => Results.Problem(
        statusCode: StatusCodes.Status400BadRequest,
        title: $"Header '{Name}' is required for this operation and must be 8–100 URL-safe characters.");
}
```

```csharp
namespace Acme.Shared.Application.Dispatch;

// Same shape as in 02: the response type is fixed at compile time, so no runtime check is needed.
public interface IReplayableCommand : ICommand<Result<OperationSyncResult>>
{
    string OperationId { get; }   // from the Idempotency-Key header
}

public interface IRedriveEligibleCommand : IReplayableCommand
{
    // Sanitized: no tokens, secrets, PII or blobs; enough to rebuild the command.
    string ToSanitizedReplayPayload();
}

[AttributeUsage(AttributeTargets.Property | AttributeTargets.Parameter)]
public sealed class ExcludeFromRequestHashAttribute : Attribute;
```

### 8.2 Registro de idempotencia y estados

`IdempotencyRecord` es una tabla de infraestructura (esquema `infra`) con su **propio `DbContext`** (dueño `ReadWrite`, único escritor `IIdempotencyStore`). Su propio contexto permite que la reserva se guarde **antes** e **independientemente** de la transacción de negocio. No se registra con `AddEfPersistence`, así que el `IUnitOfWorkCoordinator` no lo ve (ver `03-…` §6).

```csharp
namespace Acme.Shared.Idempotency;

public enum ProcessingStatus { InProgress = 0, Finalized = 1 }
public enum ReviewStatus { None = 0, UnderReview = 1, Resolved = 2 }

public sealed class IdempotencyRecord
{
    public required string IdempotencyKey { get; init; }   // "{OperationId}:{CommandType}" (CommandType = Type.FullName), PK
    public required string OperationId { get; init; }
    public required string CommandType { get; init; }
    public required string Module { get; init; }
    public required string RequestHash { get; init; }
    public required string UserId { get; init; }          // submitter, for replay authorization
    public ProcessingStatus ProcessingStatus { get; set; } = ProcessingStatus.InProgress;
    public string? OutcomeCategory { get; set; }          // OperationStatus name
    public string? ResponseJson { get; set; }             // replay-safe OperationSyncResult
    public DateTimeOffset CreatedAt { get; init; }
    public DateTimeOffset LastAttemptAt { get; set; }
    public int AttemptCount { get; set; }
    public DateTimeOffset InProgressExpiresAt { get; set; }
    public DateTimeOffset ExpiresAt { get; set; }         // retention
    public DateTimeOffset? FinalizedAt { get; set; }
    public string? LastErrorCode { get; set; }
    public ReviewStatus ReviewStatus { get; set; }
    public string? ReviewedBy { get; set; }
    public DateTimeOffset? ReviewedAt { get; set; }
    public string? ReviewNote { get; set; }
    public bool RedriveEligible { get; set; }
    public string? RedrivePayloadJson { get; set; }      // server-side only, never projected
}

public sealed class IdempotencyRecordConfiguration : IEntityTypeConfiguration<IdempotencyRecord>
{
    public void Configure(EntityTypeBuilder<IdempotencyRecord> e)
    {
        e.ToTable("IdempotencyRecord", "infra");
        e.HasKey(r => r.IdempotencyKey);
        e.Property(r => r.IdempotencyKey).HasMaxLength(420);
        e.Property(r => r.OperationId).HasMaxLength(100).IsRequired();
        e.Property(r => r.CommandType).HasMaxLength(300).IsRequired();
        e.Property(r => r.Module).HasMaxLength(100).IsRequired();
        e.Property(r => r.RequestHash).HasMaxLength(80).IsRequired();
        e.Property(r => r.UserId).HasMaxLength(200).IsRequired();
        e.Property(r => r.ProcessingStatus).HasConversion<string>().HasMaxLength(16);
        e.Property(r => r.OutcomeCategory).HasMaxLength(40);
        e.Property(r => r.ReviewStatus).HasConversion<string>().HasMaxLength(16).HasDefaultValue(ReviewStatus.None);
        e.Property(r => r.LastErrorCode).HasMaxLength(100);
        e.Property(r => r.ReviewedBy).HasMaxLength(200);
        e.Property(r => r.ReviewNote).HasMaxLength(2000);
        // The race arbiter: a duplicate reservation loses to this constraint.
        e.HasIndex(r => new { r.OperationId, r.CommandType }).IsUnique();
        e.HasIndex(r => r.InProgressExpiresAt);
        e.HasIndex(r => new { r.ExpiresAt, r.IdempotencyKey });   // keyset purge
        e.HasIndex(r => new { r.ProcessingStatus, r.OutcomeCategory });
    }
}

public sealed class IdempotencyDbContext(DbContextOptions<IdempotencyDbContext> options) : DbContext(options)
{
    public DbSet<IdempotencyRecord> Records => Set<IdempotencyRecord>();
    protected override void OnModelCreating(ModelBuilder b) => b.ApplyConfiguration(new IdempotencyRecordConfiguration());
}

// Design time (03 §14): outbox + idempotency in one call.
public static class SharedInfrastructureSchema
{
    public static ModelBuilder ConfigureSharedInfrastructureSchema(this ModelBuilder modelBuilder)
    {
        modelBuilder.ConfigureOutboxSchema();
        modelBuilder.ApplyConfiguration(new IdempotencyRecordConfiguration());
        return modelBuilder;
    }
}
```

### 8.3 Store: reservar, finalizar, reclamar con CAS

```csharp
public sealed record ReservationResult(bool Won, IdempotencyRecord? Existing);

public interface IIdempotencyStore
{
    Task<IdempotencyRecord?> FindAsync(string key, CancellationToken ct);
    Task<ReservationResult> TryReserveAsync(IdempotencyRecord reservation, CancellationToken ct);
    Task FinalizeAsync(string key, string outcome, string? responseJson, CancellationToken ct);
    Task<bool> TryReclaimStaleAsync(string key, DateTimeOffset now, DateTimeOffset newLeaseUntil, CancellationToken ct);
}

internal sealed class EfIdempotencyStore(IdempotencyDbContext db, TimeProvider clock) : IIdempotencyStore
{
    public Task<IdempotencyRecord?> FindAsync(string key, CancellationToken ct) =>
        db.Records.AsNoTracking().FirstOrDefaultAsync(r => r.IdempotencyKey == key, ct);

    public async Task<ReservationResult> TryReserveAsync(IdempotencyRecord reservation, CancellationToken ct)
    {
        db.Records.Add(reservation);
        try
        {
            await db.SaveChangesAsync(ct);   // independent commit: the reservation exists before any business work
            return new(true, null);
        }
        catch (DbUpdateException ex) when (IsUniqueViolation(ex))
        {
            db.Entry(reservation).State = EntityState.Detached;
            return new(false, await FindAsync(reservation.IdempotencyKey, ct));
        }
    }

    public Task FinalizeAsync(string key, string outcome, string? responseJson, CancellationToken ct) =>
        // Only an InProgress record is finalized; a concurrent finalize is a no-op.
        db.Records.Where(r => r.IdempotencyKey == key && r.ProcessingStatus == ProcessingStatus.InProgress)
            .ExecuteUpdateAsync(s => s
                .SetProperty(r => r.ProcessingStatus, ProcessingStatus.Finalized)
                .SetProperty(r => r.OutcomeCategory, outcome)
                .SetProperty(r => r.ResponseJson, responseJson)
                .SetProperty(r => r.FinalizedAt, clock.GetUtcNow()), ct);

    public async Task<bool> TryReclaimStaleAsync(string key, DateTimeOffset now, DateTimeOffset newLeaseUntil, CancellationToken ct) =>
        // Compare-and-swap: of two racing requests, exactly one flips the row and re-executes.
        await db.Records
            .Where(r => r.IdempotencyKey == key && r.ProcessingStatus == ProcessingStatus.InProgress && r.InProgressExpiresAt <= now)
            .ExecuteUpdateAsync(s => s
                .SetProperty(r => r.InProgressExpiresAt, newLeaseUntil)
                .SetProperty(r => r.LastAttemptAt, now)
                .SetProperty(r => r.AttemptCount, r => r.AttemptCount + 1), ct) == 1;

    // SQL Server 2627/2601. For PostgreSQL check PostgresException.SqlState == "23505".
    private static bool IsUniqueViolation(DbUpdateException ex) =>
        ex.InnerException is Microsoft.Data.SqlClient.SqlException { Number: 2627 or 2601 };
}

public static class IdempotencyServiceCollectionExtensions
{
    // Same registration helper as every writable context (03 §10): retries, command timeout, guard interceptor.
    public static IServiceCollection AddIdempotency(
        this IServiceCollection services,
        string connectionStringName = DbContextRegistrationExtensions.DefaultConnectionStringName)
    {
        services.AddWritableDbContext<IdempotencyDbContext>(connectionStringName);
        services.TryAddSingleton(TimeProvider.System);
        services.AddScoped<IIdempotencyStore, EfIdempotencyStore>();
        return services;
    }
}
```

### 8.4 Hash de la petición: solo la carga de negocio

La misma clave con **otra carga** es un error del cliente (`RejectedValidation`). El hash excluye `OperationId` y todo lo marcado como metadato (`[ExcludeFromRequestHash]`: id de dispositivo, referencia de cola del cliente, marcas de tiempo del cliente), para que un reintento legítimo desde otro dispositivo no se rechace. Se versiona (`v1:`) para poder cambiar el algoritmo sin rechazar reintentos en curso.

```csharp
public static class RequestHash
{
    private static readonly JsonSerializerOptions Options = new()
    {
        TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { ExcludeMetadata } },
    };

    private static void ExcludeMetadata(JsonTypeInfo info)
    {
        if (info.Kind != JsonTypeInfoKind.Object) return;
        var ctorParams = info.Type.GetConstructors().SelectMany(c => c.GetParameters())
            .Where(p => p.IsDefined(typeof(ExcludeFromRequestHashAttribute), inherit: true))
            .Select(p => p.Name).ToHashSet(StringComparer.OrdinalIgnoreCase);

        for (var i = info.Properties.Count - 1; i >= 0; i--)
        {
            var p = info.Properties[i];
            var excluded = p.Name == nameof(IReplayableCommand.OperationId)
                || ctorParams.Contains(p.Name)
                || (p.AttributeProvider?.IsDefined(typeof(ExcludeFromRequestHashAttribute), inherit: true) ?? false);
            if (excluded) info.Properties.RemoveAt(i);
        }
    }

    public static string Compute(object command)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(command, command.GetType(), Options);
        return "v1:" + Convert.ToHexString(SHA256.HashData(bytes));
    }
}
```

### 8.5 `IdempotencyBehavior`

Etapa `PipelineStage.Idempotency`: **después** de la autorización (el permiso del comando se revalida en cada envío, también en los replays) y **antes** del `TransactionBehavior`. Se registra con la extensión del `PipelineBuilder` de `02-dispatcher-y-pipeline.md`:

```csharp
namespace Acme.Shared.Application.Behaviors;

public static class IdempotencyPipelineExtensions
{
    // Level 3. UseOutboxEnqueue() is defined in 02 next to the other stages.
    public static PipelineBuilder UseIdempotency(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.Idempotency, typeof(IdempotencyBehavior<,>));
}

// Host composition (once):
services.AddAcmePipeline(p => p
    .UseObservability()
    .UseValidation()
    .UseAuthorization()
    .UseIdempotency()
    .UseTransaction()
    .UseOutboxEnqueue());
```

Los nombres `UseObservability()`… son los de `02` §pipeline; el orden lo fija `PipelineStage`, no el orden de las llamadas.

```csharp
public sealed class IdempotencyOptions
{
    public const string Section = "Idempotency";
    public TimeSpan InProgressLease { get; set; } = TimeSpan.FromMinutes(2);
    public int RetentionDays { get; set; } = 30;
}

public sealed class IdempotencyBehavior<TRequest, TResponse>(
    IIdempotencyStore store,
    IReplayRecoveryDecider decider,
    IReplayAuthorizationGuard authorization,
    ICurrentUser currentUser,
    IRequestContext requestContext,
    IdempotencyOptions options,
    TimeProvider clock,
    ILogger<IdempotencyBehavior<TRequest, TResponse>> logger,
    OutboxProducerRegistry? producers = null) : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    public async Task<TResponse> HandleAsync(TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        if (request is not IReplayableCommand replayable) return await next(ct);   // Online-only: true bypass
        // IReplayableCommand : ICommand<Result<OperationSyncResult>>, so TResponse is that type by construction.

        // FullName, not Name: two modules may have a command with the same short name.
        var commandType = typeof(TRequest).FullName!;
        var key = $"{replayable.OperationId}:{commandType}";
        var hash = RequestHash.Compute(request);
        var now = clock.GetUtcNow();

        var existing = await store.FindAsync(key, ct);
        if (existing is not null)
            return await RouteExistingAsync(existing, hash, next, now, ct);

        var reservation = new IdempotencyRecord
        {
            IdempotencyKey = key,
            OperationId = replayable.OperationId,
            CommandType = commandType,
            Module = producers?.For(typeof(TRequest))?.Module ?? typeof(TRequest).Assembly.GetName().Name!,
            RequestHash = hash,
            UserId = currentUser.UserId,
            CreatedAt = now, LastAttemptAt = now, AttemptCount = 1,
            InProgressExpiresAt = now + options.InProgressLease,
            ExpiresAt = now.AddDays(Math.Max(0, options.RetentionDays)),
            RedriveEligible = request is IRedriveEligibleCommand,
            RedrivePayloadJson = (request as IRedriveEligibleCommand)?.ToSanitizedReplayPayload(),
        };

        var reserved = await store.TryReserveAsync(reservation, ct);
        if (!reserved.Won)
            return reserved.Existing is { } winner ? await RouteExistingAsync(winner, hash, next, now, ct) : InProgress();

        return await ExecuteAndFinalizeAsync(key, next, ct);
    }

    private async Task<TResponse> RouteExistingAsync(
        IdempotencyRecord existing, string hash, RequestHandlerDelegate<TResponse> next, DateTimeOffset now, CancellationToken ct)
    {
        if (!string.Equals(existing.RequestHash, hash, StringComparison.Ordinal))
            return Sync(existing.OperationId, OperationStatus.RejectedValidation, null, now, "idempotency_key_payload_mismatch");

        if (existing.ProcessingStatus == ProcessingStatus.Finalized)
            return await ReplayAsync(existing, ct);

        if (existing.InProgressExpiresAt > now)
            return InProgress();

        // Stale reservation: decide from durable evidence (§1.5, §8.7).
        var decision = await decider.DecideAsync(existing, ct);
        switch (decision.Action)
        {
            case RecoveryAction.FinalizeFromMarker:
                await store.FinalizeAsync(existing.IdempotencyKey, decision.OutcomeCategory!, decision.ResponseJson, ct);
                return await ReplayAsync((await store.FindAsync(existing.IdempotencyKey, ct))!, ct);

            case RecoveryAction.ReExecute:
                return await store.TryReclaimStaleAsync(existing.IdempotencyKey, now, now + options.InProgressLease, ct)
                    ? await ExecuteAndFinalizeAsync(existing.IdempotencyKey, next, ct)
                    : InProgress();

            default:
                await store.FinalizeAsync(existing.IdempotencyKey, nameof(OperationStatus.FailedNeedsManualReview), null, ct);
                return Sync(existing.OperationId, OperationStatus.FailedNeedsManualReview, null, now, null);
        }
    }

    private async Task<TResponse> ExecuteAndFinalizeAsync(string key, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        // Inner behaviors: Transaction saves business + outbox rows + ProcessedOperation marker in one SaveChanges.
        var response = await next(ct);
        if (response is Result { IsSuccess: false })
            return response;   // nothing saved; the reservation expires and the next submission re-executes

        var sync = ((Result<OperationSyncResult>)(object)response!).Value;
        try
        {
            await store.FinalizeAsync(key, sync.Status.ToString(), JsonSerializer.Serialize(sync), ct);
        }
        catch (Exception ex)
        {
            // Business is already saved with its marker; the next submission finalizes from the marker (§8.6).
            logger.LogWarning(ex, "Idempotency finalize failed for {Key}; the marker will recover it", key);
        }
        return response;
    }

    private async Task<TResponse> ReplayAsync(IdempotencyRecord record, CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        if (!await authorization.CanViewAsync(record, ct))
            return Sync(record.OperationId, OperationStatus.RejectedAuthorization, null, now, null);

        var original = record.ResponseJson is null
            ? null
            : JsonSerializer.Deserialize<OperationSyncResult>(record.ResponseJson, JsonSerializerOptions.Web);
        return Sync(record.OperationId, OperationStatus.AlreadyProcessed, original?.ServerState, record.FinalizedAt ?? now, null);
    }

    private TResponse Sync(string operationId, OperationStatus status, string? serverState, DateTimeOffset at, string? conflict) =>
        (TResponse)(object)Result.Success(new OperationSyncResult(
            operationId, typeof(TRequest).FullName!, status, serverState, Retryable: false,
            ConflictReason: conflict, CorrelationId: requestContext.CorrelationId, ProcessedAt: at));

    private static TResponse InProgress() =>
        (TResponse)(object)Result.Failure<OperationSyncResult>(Error.Conflict(
            "idempotency.in_progress", "An operation with this Idempotency-Key is already in progress; retry later."));
}
```

El mapeo HTTP de `idempotency.in_progress` añade `Retry-After: 2` a la respuesta 409 (ver `01-…` §errores).

### 8.6 Finalizar de forma coherente con el commit de negocio

**El problema:** la reserva vive en su propio contexto (tiene que guardarse antes). Si la finalización también se guarda en ese contexto **después** del commit de negocio, hay una ventana: el negocio y el outbox ya están guardados, el proceso cae y el registro queda `InProgress` sin respuesta. Si la recuperación no sabe que el negocio se guardó, re-ejecuta y **duplica**.

**Opciones consideradas:**
- Compartir la transacción física entre el contexto de idempotencia y el del módulo (misma conexión + `UseTransaction`). Funciona, pero obliga a que los contextos compartan conexión (excepción documentada en `03-…` §6) y complica la estrategia de reintentos de EF.
- Mapear `IdempotencyRecord` como `ReadWrite` en cada contexto de módulo. Rompe "un escritor por tabla".
- **Elegida: marca de operación procesada en el mismo `SaveChanges` que el negocio.** El `OutboxEnqueueBehavior` añade una fila `ProcessedOperation` (clave + respuesta replay-safe) al contexto del módulo (`InsertOnly`); el `TransactionBehavior` la guarda junto al cambio de negocio y las intenciones. La finalización del registro pasa a ser una **caché**: si falla o no llega a ocurrir, la siguiente petición encuentra la reserva caducada, el decider ve la marca y finaliza con la respuesta exacta, sin re-ejecutar.

La fuente de verdad de "¿se hizo?" es la marca; el registro de idempotencia es el árbitro de concurrencia y la caché de la respuesta. El coste de la ventana se limita a que, durante el lease (2 min por defecto), los reintentos reciben 409.

### 8.7 Decider de recuperación de reservas caducadas

```csharp
public enum RecoveryAction { ReExecute = 0, FinalizeFromMarker = 1, ManualReview = 2 }

public sealed record RecoveryDecision(RecoveryAction Action, string? OutcomeCategory = null, string? ResponseJson = null);

public interface IReplayRecoveryDecider
{
    Task<RecoveryDecision> DecideAsync(IdempotencyRecord record, CancellationToken ct);
}

// Optional port for modules that make Category-1 (synchronous authoritative) calls with their own ledger.
public interface IAuthoritativeAttemptEvidence
{
    string Module { get; }
    Task<bool> HasAttemptWithPossibleEffectAsync(string operationId, CancellationToken ct);
}

public sealed class EvidenceReplayRecoveryDecider(
    OutboxOpsDbContext evidence, IEnumerable<IAuthoritativeAttemptEvidence> authoritative) : IReplayRecoveryDecider
{
    public async Task<RecoveryDecision> DecideAsync(IdempotencyRecord record, CancellationToken ct)
    {
        var marker = await evidence.ProcessedOperations
            .FirstOrDefaultAsync(p => p.OperationId == record.OperationId && p.CommandType == record.CommandType, ct);
        if (marker is not null)
            return new(RecoveryAction.FinalizeFromMarker, marker.OutcomeCategory, marker.ResponseJson);

        foreach (var source in authoritative.Where(a => a.Module == record.Module))
            if (await source.HasAttemptWithPossibleEffectAsync(record.OperationId, ct))
                return new(RecoveryAction.ManualReview);

        return new(RecoveryAction.ReExecute);   // nothing durable happened
    }
}
```

El decider lee con `OutboxOpsDbContext` (`ReadOnly` para `ProcessedOperation`): la API gana una ruta de **lectura**, nunca de escritura del ciclo de vida.

### 8.8 Revalidación real de autorización en el replay

Dos capas:
1. **Permiso del comando**: el `AuthorizationBehavior` va antes que el de idempotencia, así que cada envío (incluido un replay) comprueba el permiso actual. Si el usuario lo perdió estando offline recibe 403 y **no** se re-ejecuta nada.
2. **Ver la respuesta guardada**: solo quien la envió, o quien tenga `Ops.ViewAnyOperation`. Si no, `RejectedAuthorization` sin `ServerState`. Nunca se expone estado cacheado a quien no debe verlo.

```csharp
public interface IReplayAuthorizationGuard
{
    Task<bool> CanViewAsync(IdempotencyRecord record, CancellationToken ct);
}

public sealed class SubmitterReplayAuthorizationGuard(ICurrentUser currentUser, IUserPermissionsQuery permissions)
    : IReplayAuthorizationGuard
{
    public const string ViewAnyOperation = "Ops.ViewAnyOperation";
    private static readonly IReadOnlySet<string> ViewAny = new HashSet<string>(StringComparer.Ordinal) { ViewAnyOperation };

    public async Task<bool> CanViewAsync(IdempotencyRecord record, CancellationToken ct) =>
        string.Equals(record.UserId, currentUser.UserId, StringComparison.Ordinal)
        || await permissions.HasAnyPermissionAsync(currentUser.UserId, ViewAny, ct);
}
```

`IUserPermissionsQuery` es el puerto que implementa el módulo `Authorization` (ver `02-dispatcher-y-pipeline.md` §autorización). Es la misma consulta que usa el `AuthorizationPipelineBehavior`, así que el replay se decide con los permisos **actuales**, no con los del momento del envío original.

### 8.9 Re-drive de comando (operador)

Solo para comandos `IRedriveEligibleCommand` con un reconstructor registrado (`ReplayCommandRegistration(commandType, json => command)`). Pasos: leer el registro → pedir decisión al decider → si es `ReExecute`, **reabrir** el registro de forma atómica (`UPDATE … WHERE ProcessingStatus = 'Finalized'` → `InProgress` con el lease ya vencido y el hash del comando reconstruido) y despachar el comando reconstruido con `ISender` por el **pipeline completo** (lo reclamará por la rama de reserva caducada y lo ejecutará una vez); si es `FinalizeFromMarker` o `ManualReview`, solo anotar (`ReviewStatus`, `ReviewedBy`, `ReviewedAt`, `ReviewNote`). Un segundo re-drive concurrente pierde la reapertura (409). Si el registro sigue `InProgress` caducado, responde con su estado real, no con "concurrente". Exige `Ops.ReplayAllowance`. Si el comando ya se guardó y lo que falló es la entrega del efecto, el camino correcto es el re-drive de efecto (§7).

---

## 9. Retención y purga

Un `BackgroundService` aparte en el worker (`RetentionPurgeWorker`), con su propio intervalo (p. ej. cada 6 h, primera vuelta tras un intervalo completo) y un `try/catch` por paso: un fallo de purga nunca bloquea la entrega. Todas las purgas pasan por `OutboxDbContext` o `IdempotencyDbContext`, los dueños de esas tablas.

| Qué | Se borra | Se conserva siempre |
|---|---|---|
| `OutboxMessage` + `OutboxAttempt` | `Succeeded` con `ProcessedAt` hace más de 30 días (primero intentos, luego mensajes) | `Parked` y cualquier no terminal |
| `OutboxRedriveRequest` | Cerradas hace más de 90 días | Pendientes |
| `IdempotencyRecord` | `Finalized` con `ExpiresAt < now` | `InProgress` (cualquier edad), `FailedNeedsManualReview`, `PendingExternalConfirmation`, y cualquier operación con un mensaje de outbox no `Succeeded` |
| `ProcessedOperation` | `CreatedAt` anterior a la retención de idempotencia **más un margen** (p. ej. 30 + 7 días) | Lo demás |
| Bytes de módulo (p. ej. documentos) | 90 días después de su disposición terminal | Pendientes |

La marca se purga **después** que su registro: si se borrara antes, una reserva `InProgress` aún viva no encontraría evidencia y re-ejecutaría. Por la misma razón, `PendingExternalSync` no se conserva "por categoría": se conserva mientras su mensaje no esté `Succeeded` (comprobación de vínculo abierto), y después se purga.

```csharp
public sealed class RetentionOptions
{
    public int IntervalMinutes { get; set; } = 360;
    public int OutboxSucceededDays { get; set; } = 30;
    public int RedriveRequestDays { get; set; } = 90;
    public int IdempotencyRetentionDays { get; set; } = 30;   // must match IdempotencyOptions.RetentionDays
    public int MarkerMarginDays { get; set; } = 7;
    public int PageSize { get; set; } = 500;
}

public sealed class RetentionPurgeWorker(
    IServiceScopeFactory scopes, RetentionOptions options, TimeProvider clock, ILogger<RetentionPurgeWorker> logger)
    : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMinutes(Math.Max(1, options.IntervalMinutes)), clock);
        while (await timer.WaitForNextTickAsync(stoppingToken))
        {
            await RunStepAsync("outbox", PurgeOutboxAsync, stoppingToken);
            await RunStepAsync("idempotency", PurgeIdempotencyAsync, stoppingToken);
            await RunStepAsync("markers", PurgeMarkersAsync, stoppingToken);
        }
    }

    private async Task RunStepAsync(string name, Func<IServiceProvider, CancellationToken, Task<int>> step, CancellationToken ct)
    {
        try
        {
            await using var scope = scopes.CreateAsyncScope();
            var deleted = await step(scope.ServiceProvider, ct);
            if (deleted > 0) logger.LogInformation("Purged {Count} rows ({Step})", deleted, name);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            logger.LogWarning(ex, "Purge step {Step} failed; retried next interval", name);   // e.g. table not migrated yet
        }
    }

    private async Task<int> PurgeOutboxAsync(IServiceProvider sp, CancellationToken ct)
    {
        var db = sp.GetRequiredService<OutboxDbContext>();
        var now = clock.GetUtcNow();
        var horizon = now.AddDays(-options.OutboxSucceededDays);
        var old = db.Messages.Where(m => m.Status == OutboxMessageStatus.Succeeded && m.ProcessedAt < horizon);
        await db.Attempts.Where(a => old.Any(m => m.Id == a.OutboxMessageId)).ExecuteDeleteAsync(ct);
        var deleted = await old.ExecuteDeleteAsync(ct);
        var requestHorizon = now.AddDays(-options.RedriveRequestDays);
        deleted += await db.RedriveRequests
            .Where(r => r.Status != OutboxRedriveRequestStatus.Pending && r.ProcessedAt < requestHorizon)
            .ExecuteDeleteAsync(ct);
        return deleted;
    }

    private async Task<int> PurgeIdempotencyAsync(IServiceProvider sp, CancellationToken ct)
    {
        var db = sp.GetRequiredService<IdempotencyDbContext>();
        var outbox = sp.GetRequiredService<OutboxDbContext>();
        var now = clock.GetUtcNow();
        var total = 0;
        DateTimeOffset? afterExpires = null;
        string? afterKey = null;

        while (true)
        {
            var q = db.Records.AsNoTracking().Where(r =>
                r.ProcessingStatus == ProcessingStatus.Finalized && r.ExpiresAt < now
                && r.OutcomeCategory != nameof(OperationStatus.FailedNeedsManualReview)
                && r.OutcomeCategory != nameof(OperationStatus.PendingExternalConfirmation));
            if (afterExpires is { } e && afterKey is { } k)
                q = q.Where(r => r.ExpiresAt > e || (r.ExpiresAt == e && string.Compare(r.IdempotencyKey, k) > 0));

            var page = await q.OrderBy(r => r.ExpiresAt).ThenBy(r => r.IdempotencyKey)
                .Take(options.PageSize).Select(r => new { r.IdempotencyKey, r.OperationId, r.ExpiresAt }).ToListAsync(ct);
            if (page.Count == 0) break;

            // Open linkage: an undelivered outbox message keeps the record (set-based, one query per page).
            var ids = page.Select(p => p.OperationId).Distinct().ToList();
            var open = (await outbox.Messages.AsNoTracking()
                    .Where(m => ids.Contains(m.OperationId) && m.Status != OutboxMessageStatus.Succeeded)
                    .Select(m => m.OperationId).Distinct().ToListAsync(ct))
                .ToHashSet(StringComparer.Ordinal);

            var keys = page.Where(p => !open.Contains(p.OperationId)).Select(p => p.IdempotencyKey).ToList();
            // Re-assert the predicate: a record reopened meanwhile (InProgress) is never deleted.
            total += await db.Records.Where(r => keys.Contains(r.IdempotencyKey)
                    && r.ProcessingStatus == ProcessingStatus.Finalized && r.ExpiresAt < now)
                .ExecuteDeleteAsync(ct);

            afterExpires = page[^1].ExpiresAt;   // keyset cursor steps over retained rows; always terminates
            afterKey = page[^1].IdempotencyKey;
            if (page.Count < options.PageSize) break;
        }
        return total;
    }

    private Task<int> PurgeMarkersAsync(IServiceProvider sp, CancellationToken ct)
    {
        var horizon = clock.GetUtcNow().AddDays(-(options.IdempotencyRetentionDays + options.MarkerMarginDays));
        return sp.GetRequiredService<OutboxDbContext>().ProcessedOperations
            .Where(p => p.CreatedAt < horizon).ExecuteDeleteAsync(ct);
    }
}
```

El worker registra `AddIdempotency()` solo para la purga: nunca reserva ni finaliza.

---

## 10. Ejemplo completo: módulo `DocumentArchive`

Caso: tras confirmar un pedido, el cliente sube el albarán firmado (PDF). El documento se guarda localmente y se sube al **gestor documental externo** (categoría 2, no obligatorio para completar el pedido). El gestor no admite clave de idempotencia, pero sí buscar por un metadato que ponemos nosotros (`externalKey`).

Nombres: esquema `docs`; tipo de mensaje `"DocumentArchive.UploadDocument"`; clave de deduplicación `"DocumentArchive.UploadDocument:{operationId}"`.

### 10.1 Entidad y contexto

```csharp
namespace Acme.Modules.DocumentArchive.Domain;

public enum PendingDocumentStatus { Pending = 0, Confirmed = 1, Parked = 2 }

public sealed class PendingDocument
{
    private PendingDocument() { }   // EF

    public PendingDocument(Guid id, string operationId, Guid orderId, string fileName, string contentType,
                           byte[] content, DateTimeOffset createdAt)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operationId);
        ArgumentException.ThrowIfNullOrWhiteSpace(fileName);
        ArgumentNullException.ThrowIfNull(content);
        Id = id; OperationId = operationId; OrderId = orderId; FileName = fileName;
        ContentType = contentType; Content = content; CreatedAt = createdAt;
        Status = PendingDocumentStatus.Pending;
    }

    public Guid Id { get; private set; }
    public string OperationId { get; private set; } = "";
    public Guid OrderId { get; private set; }
    public string FileName { get; private set; } = "";
    public string ContentType { get; private set; } = "";
    public byte[] Content { get; private set; } = [];
    public PendingDocumentStatus Status { get; private set; }
    public string? ExternalId { get; private set; }
    public DateTimeOffset CreatedAt { get; private set; }
    public DateTimeOffset? TerminalAt { get; private set; }   // starts the 90-day retention

    public void Confirm(string externalId, DateTimeOffset at)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(externalId);
        ExternalId = externalId;
        Status = PendingDocumentStatus.Confirmed;
        TerminalAt = at;                      // supersedes a previous park
    }

    public void Park(DateTimeOffset at)
    {
        if (Status == PendingDocumentStatus.Confirmed) return;
        Status = PendingDocumentStatus.Parked;
        TerminalAt ??= at;
    }
}
```

```csharp
namespace Acme.Modules.DocumentArchive.Infrastructure.Persistence;

public static class DocumentArchiveSchema
{
    // Shared with the design-time migrations context (03 §14).
    public static ModelBuilder ConfigureDocumentArchiveSchema(this ModelBuilder modelBuilder)
    {
        modelBuilder.Entity<PendingDocument>(b =>
        {
            b.ToTable("PendingDocuments", "docs");
            b.HasKey(d => d.Id);
            b.Property(d => d.OperationId).HasMaxLength(100).IsRequired();
            b.Property(d => d.FileName).HasMaxLength(260).IsRequired();
            b.Property(d => d.ContentType).HasMaxLength(100).IsRequired();
            b.Property(d => d.Content).IsRequired();
            b.Property(d => d.Status).HasConversion<string>().HasMaxLength(20);
            b.Property(d => d.ExternalId).HasMaxLength(200);
            b.HasIndex(d => d.OperationId).IsUnique();
            b.HasIndex(d => d.TerminalAt);
        });
        return modelBuilder;
    }
}

public sealed class DocumentArchiveDbContext(DbContextOptions<DocumentArchiveDbContext> options) : DbContext(options)
{
    public DbSet<PendingDocument> PendingDocuments => Set<PendingDocument>();   // ReadWrite: the module owns it

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        base.OnModelCreating(modelBuilder);
        modelBuilder.ConfigureDocumentArchiveSchema();
        // OutboxMessage + ProcessedOperation enlisted InsertOnly: saved atomically here, lifecycle owned by the worker.
        modelBuilder.ApplyOutboxProducer();
    }
}
```

### 10.2 Mensaje, comando y handler (API)

```csharp
namespace Acme.Modules.DocumentArchive.Contracts;

// Reference only: the bytes stay in PendingDocument (small outbox rows, no PII in the payload).
public sealed record UploadDocument(Guid DocumentId) : IOutboxMessage
{
    public static string MessageType => "DocumentArchive.UploadDocument";
}
```

```csharp
namespace Acme.Modules.DocumentArchive.Application.ArchiveDocument;

public sealed record ArchiveDocumentCommand(
    string OperationId,
    Guid OrderId,
    string FileName,
    string ContentType,
    byte[] Content,
    [ExcludeFromRequestHash] string? DeviceId) : IReplayableCommand;

internal sealed class ArchiveDocumentValidator : AbstractValidator<ArchiveDocumentCommand>
{
    public ArchiveDocumentValidator()
    {
        RuleFor(c => c.FileName).NotEmpty().MaximumLength(260);
        RuleFor(c => c.ContentType).Equal("application/pdf");
        RuleFor(c => c.Content).NotEmpty().Must(b => b.Length <= 20 * 1024 * 1024).WithMessage("Max 20 MB.");
    }
}

internal sealed class ArchiveDocumentHandler(
    IRepository<PendingDocument> documents,
    IRequestContext requestContext,
    TimeProvider clock) : ICommandHandler<ArchiveDocumentCommand, Result<OperationSyncResult>>
{
    public Task<Result<OperationSyncResult>> HandleAsync(ArchiveDocumentCommand command, CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        var document = new PendingDocument(Guid.CreateVersion7(), command.OperationId, command.OrderId,
                                           command.FileName, command.ContentType, command.Content, now);
        documents.Add(document);   // enlist only (repositories do not save — see 03)

        var result = new OperationSyncResult(
            command.OperationId, typeof(ArchiveDocumentCommand).FullName!, OperationStatus.PendingExternalSync,
            ServerState: JsonSerializer.Serialize(new { documentId = document.Id, status = "PendingExternalSync" }),
            Retryable: false, ConflictReason: null, CorrelationId: requestContext.CorrelationId, ProcessedAt: now)
        {
            OutboxIntents =
            [
                OutboxIntent.Create(new UploadDocument(document.Id), command.OperationId,
                                    nameof(PendingDocument), document.Id.ToString()),
            ],
        };
        return Task.FromResult(Result.Success(result));
    }
}
```

Endpoint:

```csharp
internal static class DocumentArchiveEndpoints
{
    public static IEndpointRouteBuilder MapDocumentArchiveEndpoints(this IEndpointRouteBuilder app)
    {
        app.MapPost("/orders/{orderId:guid}/documents", async (
                Guid orderId,
                [FromHeader(Name = IdempotencyKeyHeader.Name)] string? idempotencyKey,
                [FromHeader(Name = "X-Device-Id")] string? deviceId,
                IFormFile file, ISender sender, CancellationToken ct) =>
            {
                if (!IdempotencyKeyHeader.IsValid(idempotencyKey)) return IdempotencyKeyHeader.Missing();

                using var buffer = new MemoryStream();
                await file.CopyToAsync(buffer, ct);

                var result = await sender.SendAsync(new ArchiveDocumentCommand(
                    idempotencyKey!, orderId, file.FileName, file.ContentType, buffer.ToArray(), deviceId), ct);
                return result.ToHttpResult();   // replay-aware mapping (§1.4)
            })
            .DisableAntiforgery()
            .RequireAuthorization("Documents.Archive");
        return app;
    }
}
```

Composición en `Acme.Api` (módulo completo en `05-modulo-de-ejemplo-y-composicion.md`):

```csharp
builder.Services.AddWritableDbContext<DocumentArchiveDbContext>();                              // 03 §10
builder.Services.AddEfPersistence<DocumentArchiveDbContext>();                                   // 03 §7
builder.Services.AddOutboxProducer<DocumentArchiveDbContext>(typeof(DocumentArchiveModule).Assembly, "DocumentArchive");

// Shared (once per API)
builder.Services.AddWritableDbContext<OutboxOpsDbContext>();
builder.Services.AddScoped<OutboxOperationsService>();
builder.Services.AddIdempotency();
builder.Services.AddSingleton(builder.Configuration.GetSection(IdempotencyOptions.Section).Get<IdempotencyOptions>() ?? new());
builder.Services.AddScoped<IReplayRecoveryDecider, EvidenceReplayRecoveryDecider>();
builder.Services.AddScoped<IReplayAuthorizationGuard, SubmitterReplayAuthorizationGuard>();
```

Al ejecutar el comando: `IdempotencyBehavior` reserva `"{key}:ArchiveDocumentCommand"` (commit propio) → `TransactionBehavior` → `OutboxEnqueueBehavior` enlista el `OutboxMessage` y la `ProcessedOperation` en `DocumentArchiveDbContext` → el `IUnitOfWorkCoordinator` hace **un** `SaveChangesAsync` (documento + mensaje + marca) → `IdempotencyBehavior` finaliza con la respuesta.

### 10.3 Adaptador del gestor documental externo

```csharp
namespace Acme.Modules.DocumentArchive.Application.Ports;

public sealed record DmsUploadRequest(string ExternalKey, string FileName, string ContentType, byte[] Content, Guid OrderId);

public abstract record DmsUploadResult
{
    public sealed record Uploaded(string ExternalId) : DmsUploadResult;
    public sealed record Rejected(string Code) : DmsUploadResult;          // permanent (4xx, validation)
    public sealed record NotSent(string Code) : DmsUploadResult;           // certainly not applied (connect error, 503/429)
    public sealed record OutcomeUnknown(string Code) : DmsUploadResult;    // timeout, 500/502/504 after sending
}

public interface IExternalDmsClient
{
    Task<DmsUploadResult> UploadAsync(DmsUploadRequest request, CancellationToken ct);
    Task<string?> FindByExternalKeyAsync(string externalKey, CancellationToken ct);   // query-before-retry
}
```

```csharp
namespace Acme.Modules.DocumentArchive.Infrastructure.Dms;

public sealed class DmsOptions
{
    public const string Section = "ExternalServices:DocumentStore";
    public Uri BaseAddress { get; set; } = null!;
    public int TimeoutSeconds { get; set; } = 60;
}

internal sealed class HttpExternalDmsClient(HttpClient http, ILogger<HttpExternalDmsClient> logger) : IExternalDmsClient
{
    public async Task<DmsUploadResult> UploadAsync(DmsUploadRequest request, CancellationToken ct)
    {
        var file = new ByteArrayContent(request.Content);
        file.Headers.ContentType = new MediaTypeHeaderValue(request.ContentType);
        using var content = new MultipartFormDataContent
        {
            { file, "file", request.FileName },
            { new StringContent(request.ExternalKey), "externalKey" },
            { new StringContent(request.OrderId.ToString()), "orderId" },
        };

        // Sanitized log: key and size only, never content or credentials.
        logger.LogInformation("DMS upload {ExternalKey} ({Bytes} bytes)", request.ExternalKey, request.Content.Length);

        HttpResponseMessage response;
        try
        {
            response = await http.PostAsync("documents", content, ct);
        }
        catch (HttpRequestException ex) when (ex.HttpRequestError is HttpRequestError.ConnectionError or HttpRequestError.NameResolutionError)
        {
            return new DmsUploadResult.NotSent("dms.connection");
        }
        catch (HttpRequestException)
        {
            return new DmsUploadResult.OutcomeUnknown("dms.transport");   // may have been sent
        }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested)
        {
            return new DmsUploadResult.OutcomeUnknown("dms.timeout");
        }

        using (response)
        {
            var status = (int)response.StatusCode;
            if (response.IsSuccessStatusCode)
            {
                var body = await response.Content.ReadFromJsonAsync<UploadResponse>(ct);
                return string.IsNullOrWhiteSpace(body?.Id)
                    ? new DmsUploadResult.OutcomeUnknown("dms.missing_id")   // it may exist without us knowing its id
                    : new DmsUploadResult.Uploaded(body.Id);
            }
            return status switch
            {
                503 or 429 => new DmsUploadResult.NotSent($"dms.http_{status}"),
                >= 500 or 408 => new DmsUploadResult.OutcomeUnknown($"dms.http_{status}"),
                _ => new DmsUploadResult.Rejected($"dms.http_{status}"),
            };
        }
    }

    public async Task<string?> FindByExternalKeyAsync(string externalKey, CancellationToken ct)
    {
        var found = await http.GetFromJsonAsync<UploadResponse[]>(
            $"documents?externalKey={Uri.EscapeDataString(externalKey)}", ct);
        return found?.FirstOrDefault()?.Id;
    }

    private sealed record UploadResponse(string? Id);
}

public static class DmsClientRegistration
{
    // Typed HttpClient, bounded timeout, NO retry policy (the outbox owns retries), credentials from a secret store.
    public static IServiceCollection AddDmsClient(this IServiceCollection services)
    {
        services.AddOptions<DmsOptions>().BindConfiguration(DmsOptions.Section).ValidateOnStart();
        services.AddTransient<DmsAuthHandler>();   // adds the auth header from deployment config; never committed
        services.AddHttpClient<IExternalDmsClient, HttpExternalDmsClient>((sp, c) =>
            {
                var o = sp.GetRequiredService<IOptions<DmsOptions>>().Value;
                c.BaseAddress = o.BaseAddress;
                c.Timeout = TimeSpan.FromSeconds(o.TimeoutSeconds);
            })
            .AddHttpMessageHandler<DmsAuthHandler>();
        return services;
    }
}
```

### 10.4 Handler del worker

```csharp
namespace Acme.Modules.DocumentArchive.Infrastructure.Outbox;

internal sealed class UploadDocumentHandler(
    IRepository<PendingDocument> documents,
    [FromKeyedServices(typeof(DocumentArchiveDbContext))] IUnitOfWork unitOfWork,
    IExternalDmsClient dms,
    IOutboxDeliveryContext delivery,
    TimeProvider clock,
    ILogger<UploadDocumentHandler> logger) : IOutboxMessageHandler<UploadDocument>
{
    public async Task<OutboxHandlingResult> HandleAsync(UploadDocument message, CancellationToken ct)
    {
        var document = await documents.GetByIdAsync(message.DocumentId, ct);
        if (document is null)
            return OutboxHandlingResult.Park("document_missing");   // purged or never stored: never upload a substitute

        // 1) Local dedup: already confirmed → done, no external call.
        if (document is { Status: PendingDocumentStatus.Confirmed, ExternalId: { } confirmedId })
            return OutboxHandlingResult.Done(confirmedId);

        // 2) Query-before-retry: the previous attempt may have reached the DMS.
        if (delivery.PreviousAttemptOutcomeUnknown)
        {
            var existingId = await dms.FindByExternalKeyAsync(delivery.DedupKey, ct);
            if (existingId is not null)
            {
                logger.LogInformation("DMS already had {Key}; reconciling without re-upload", delivery.DedupKey);
                return await ConfirmAsync(document, existingId, ct);
            }
        }

        // 3) Upload with our stable external key.
        var result = await dms.UploadAsync(new DmsUploadRequest(delivery.DedupKey, document.FileName,
            document.ContentType, document.Content, document.OrderId), ct);

        switch (result)
        {
            case DmsUploadResult.Uploaded ok:
                return await ConfirmAsync(document, ok.ExternalId, ct);

            case DmsUploadResult.Rejected rejected:
                document.Park(clock.GetUtcNow());
                await unitOfWork.SaveChangesAsync(ct);
                return OutboxHandlingResult.Park(rejected.Code);

            case DmsUploadResult.NotSent notSent:
                return OutboxHandlingResult.Retry(notSent.Code);

            case DmsUploadResult.OutcomeUnknown unknown:
                return OutboxHandlingResult.Unknown(unknown.Code);

            default:
                throw new InvalidOperationException($"Unmapped DMS result {result.GetType().Name}");
        }
    }

    private async Task<OutboxHandlingResult> ConfirmAsync(PendingDocument document, string externalId, CancellationToken ct)
    {
        document.Confirm(externalId, clock.GetUtcNow());
        await unitOfWork.SaveChangesAsync(ct);   // the worker's own unit of work; the outbox transition is a separate statement
        return OutboxHandlingResult.Done(externalId);
    }
}
```

`GetByIdAsync` es el método del puerto de repositorio de `03-…` (adapta si se llama distinto). Cuando los reintentos se agotan, el procesador aparca el mensaje; para que el documento empiece su ventana de retención, un job del módulo pasa a `Parked` los documentos cuyo mensaje está aparcado (lectura de `OutboxMessage`, que el contexto del módulo mapea `InsertOnly`: leer está permitido):

```csharp
internal sealed class ParkedDocumentSync(DocumentArchiveDbContext db, TimeProvider clock)
{
    public Task<int> RunAsync(CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        var parkedIds = db.Set<OutboxMessage>()
            .Where(m => m.Status == OutboxMessageStatus.Parked && m.MessageType == UploadDocument.MessageType)
            .Select(m => m.AggregateId);
        return db.PendingDocuments
            .Where(d => d.Status == PendingDocumentStatus.Pending && parkedIds.Contains(d.Id.ToString()))
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.Status, PendingDocumentStatus.Parked)
                .SetProperty(d => d.TerminalAt, now), ct);
    }
}
```

### 10.5 Registro en el worker y purga de documentos

```csharp
public static class DocumentArchiveWorkerRegistration
{
    public static IServiceCollection AddDocumentArchiveWorker(this IServiceCollection services)
    {
        services.AddWritableDbContext<DocumentArchiveDbContext>();   // 03 §10
        services.AddEfPersistence<DocumentArchiveDbContext>();   // repository + keyed IUnitOfWork for handlers (03 §7)
        services.AddDmsClient();
        services.AddOutboxHandler<UploadDocument, UploadDocumentHandler>();
        services.AddScoped<ParkedDocumentSync>();
        services.AddHostedService<DocumentRetentionWorker>();
        return services;
    }
}

internal sealed class DocumentRetentionWorker(
    IServiceScopeFactory scopes, TimeProvider clock, ILogger<DocumentRetentionWorker> logger) : BackgroundService
{
    private static readonly TimeSpan Retention = TimeSpan.FromDays(90);   // = operator re-drive window for parked uploads

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromHours(24), clock);
        while (await timer.WaitForNextTickAsync(stoppingToken))
        {
            try
            {
                await using var scope = scopes.CreateAsyncScope();
                await scope.ServiceProvider.GetRequiredService<ParkedDocumentSync>().RunAsync(stoppingToken);
                var db = scope.ServiceProvider.GetRequiredService<DocumentArchiveDbContext>();
                var cutoff = clock.GetUtcNow() - Retention;
                var deleted = await db.PendingDocuments
                    .Where(d => d.TerminalAt != null && d.TerminalAt <= cutoff)
                    .ExecuteDeleteAsync(stoppingToken);   // set-based; never loads the blobs
                if (deleted > 0) logger.LogInformation("Purged {Count} archived documents", deleted);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                logger.LogWarning(ex, "Document retention failed; retried tomorrow");
            }
        }
    }
}
```

### 10.6 Recuperación por operador

1. Un documento aparcado aparece en el health check (`parked`) y en `GET /ops/outbox/{operationId}` (`Ops.Triage`).
2. El operador, con `Ops.ReplayAllowance`, llama `POST /ops/outbox/{operationId}/redrive` con una nota → 202.
3. En el siguiente ciclo el worker re-encola el mensaje (`Pending`, `AttemptCount = 0`, `RedriveCount + 1`, mismo `DedupKey`).
4. El handler: si el último intento quedó `Unknown`, consulta el gestor por `externalKey` antes de subir; si el documento ya está confirmado, termina sin llamar.
5. Si los bytes ya se purgaron (más de 90 días), el handler aparca con `document_missing`: el operador cierra el caso y, si hace falta, el usuario sube un documento nuevo con una clave nueva.

### 10.7 Escenarios de replay y duplicados

| Escenario | Resultado |
|---|---|
| El cliente reintenta con la misma clave tras perder la respuesta | `AlreadyProcessed` con el `ServerState` original; no se crea otro documento ni otro mensaje |
| Misma clave, otro PDF | `RejectedValidation` (422) |
| Misma clave, otro `X-Device-Id` | Mismo hash (metadato excluido) → `AlreadyProcessed` |
| Dos envíos simultáneos | Uno ejecuta; el otro 409 `idempotency.in_progress` con `Retry-After` |
| La API cae tras el commit y antes de finalizar | Siguiente envío tras el lease: reserva caducada → marca encontrada → finaliza con la respuesta exacta, sin re-ejecutar |
| La API cae antes del commit | Reserva caducada → sin marca → CAS → re-ejecuta una vez |
| Otro usuario reenvía la clave de un compañero | 403 por permiso del comando, o `RejectedAuthorization` sin estado si no puede ver la operación |
| El worker cae durante la subida | Lease caduca → otro worker reclama → el intento previo pasa a `Unknown` → consulta por `externalKey` antes de subir |
| Timeout del gestor que sí guardó el documento | `Unknown` → siguiente intento lo encuentra por `externalKey` → `Done` sin duplicar |
| El gestor rechaza el PDF (4xx) | Documento y mensaje aparcados; re-drive tras corregir la causa |
| Tipo de mensaje sin handler (worker desplegado tarde) | `Parked(NoHandler)`; tras desplegar el worker correcto, re-drive de efecto |
| El contexto del módulo intenta modificar una fila de outbox | `TableAccessGuardInterceptor` lanza: `InsertOnly` |

---

## 11. Tests que merece la pena copiar

Estrategia y fixtures (Testcontainers) en `06-testing-y-reglas-de-arquitectura.md`. Los tests de claim, concurrencia y purga se ejecutan **contra el motor real**: SQLite no tiene `UPDLOCK/READPAST` ni `SKIP LOCKED` y no ordena `DateTimeOffset`.

| Test | Qué prueba |
|---|---|
| `Business_row_outbox_message_and_marker_are_saved_in_one_SaveChanges` | Atomicidad del productor |
| `Failure_result_enlists_nothing` | Un `Result` fallido no deja mensajes |
| `Writer_resolves_the_context_of_the_command_module_regardless_of_registration_order` | Registro por ensamblado |
| `Registering_two_writing_contexts_for_one_module_throws` | Un contexto productor por módulo |
| `No_unkeyed_IOutboxWriter_is_registered` | Sin registro global "gana el último" |
| `Producer_context_cannot_update_an_outbox_row` | `InsertOnly` + interceptor |
| `Outbox_tables_have_a_single_ReadWrite_owner` | `TableOwnershipValidator` (03 §8) |
| `Two_workers_claim_disjoint_messages` | Claim atómico en paralelo |
| `Claimed_message_with_expired_lease_is_reclaimed_by_another_worker` | Lease corregido |
| `Due_messages_are_claimed_oldest_first` | FIFO por `NextAttemptAt` |
| `Lifecycle_write_after_losing_the_lease_affects_no_rows` | Guarda de propiedad del lease |
| `Orphaned_pending_attempt_becomes_unknown_on_next_delivery` | Ledger → contexto de entrega |
| `Handler_queries_before_retry_when_previous_attempt_unknown` | No reintentar a ciegas |
| `Retries_exhausted_park_the_message` / `Unknown_exhausted_parks_with_OutcomeUnknown` | Parking |
| `Unregistered_message_type_is_parked_not_dropped` | Sin pérdida |
| `Backoff_stays_within_jittered_bounds` | Jitter acotado |
| `Health_is_healthy_while_messages_wait_their_backoff` | Sin falsos atascos |
| `Requeue_refuses_non_parked_message` / `Requeue_preserves_dedup_key_and_audits` | Re-drive de efecto |
| `Concurrent_submissions_execute_the_handler_once` | Reserva |
| `Stale_reservation_with_marker_finalizes_without_executing` | Ventana de finalización |
| `Stale_reservation_without_marker_reexecutes_once_under_race` | CAS |
| `Same_key_different_payload_is_rejected_validation` / `Metadata_does_not_change_request_hash` | Hash |
| `Replay_by_other_user_without_permission_returns_rejected_authorization_without_state` | Auth en replay |
| `Online_only_command_never_touches_idempotency_store` | Bypass real |
| `Purge_keeps_records_with_undelivered_outbox_and_manual_review` | Retención |

Dos ejemplos (xUnit + AwesomeAssertions; dobles escritos a mano, sin librería de mocks, como en `06-…` §3):

```csharp
[Fact]
public async Task Claimed_message_with_expired_lease_is_reclaimed_by_another_worker()
{
    await using (var seed = fixture.CreateOutboxContext())
    {
        var stale = OutboxTestData.Message(status: OutboxMessageStatus.Claimed, attemptCount: 1);
        stale.ClaimedBy = "crashed-worker";
        stale.ClaimedUntil = DateTimeOffset.UtcNow.AddMinutes(-1);
        seed.Messages.Add(stale);
        await seed.SaveChangesAsync();
    }

    var store = new EfOutboxStore(fixture.CreateOutboxContext(),
        new OutboxClaimOptions { WorkerId = "fresh-worker" }, TimeProvider.System);

    var claimed = await store.ClaimBatchAsync(10, default);

    claimed.Should().ContainSingle();
    claimed[0].ClaimedBy.Should().Be("fresh-worker");
    claimed[0].AttemptCount.Should().Be(2);
}

// Hand-written fake of the DMS port: records calls, returns scripted answers.
public sealed class FakeExternalDmsClient : IExternalDmsClient
{
    public Dictionary<string, string> ExistingByExternalKey { get; } = new(StringComparer.Ordinal);
    public Queue<DmsUploadResult> UploadResults { get; } = new();
    public List<DmsUploadRequest> Uploads { get; } = [];
    public List<string> Lookups { get; } = [];

    public Task<DmsUploadResult> UploadAsync(DmsUploadRequest request, CancellationToken ct)
    {
        Uploads.Add(request);
        return Task.FromResult(UploadResults.Count > 0 ? UploadResults.Dequeue() : new DmsUploadResult.Uploaded($"dms-{Uploads.Count}"));
    }

    public Task<string?> FindByExternalKeyAsync(string externalKey, CancellationToken ct)
    {
        Lookups.Add(externalKey);
        return Task.FromResult(ExistingByExternalKey.GetValueOrDefault(externalKey));
    }
}

[Fact]
public async Task Handler_queries_before_retry_when_previous_attempt_unknown()
{
    var key = "DocumentArchive.UploadDocument:op-1";
    var dms = new FakeExternalDmsClient { ExistingByExternalKey = { [key] = "dms-42" } };
    var document = DocumentTestData.Pending(operationId: "op-1");
    var documents = new InMemoryRepository<PendingDocument>(document);              // 06 §3.1
    var delivery = new OutboxDeliveryContext { DedupKey = key, PreviousAttemptOutcomeUnknown = true };

    var handler = new UploadDocumentHandler(documents, documents.UnitOfWork, dms, delivery,
                                            new FakeClock(DateTimeOffset.UtcNow), NullLogger<UploadDocumentHandler>.Instance);

    var result = await handler.HandleAsync(new UploadDocument(document.Id), default);

    result.Should().Be(OutboxHandlingResult.Done("dms-42"));
    dms.Lookups.Should().Equal(key);
    dms.Uploads.Should().BeEmpty();                                                  // no blind re-upload
    document.Status.Should().Be(PendingDocumentStatus.Confirmed);
    documents.SaveCalls.Should().Be(1);
}
```

Tests de arquitectura de este nivel (detalle en `06-…`): el núcleo `Acme.Shared.Outbox` no referencia `Microsoft.AspNetCore*` ni `Microsoft.Extensions.Hosting`; ningún módulo depende de `IOutboxStore`, `OutboxDbContext` ni `IIdempotencyStore`; ningún handler de comando depende de `IOutboxWriter` (las intenciones van en el resultado); todo `IReplayableCommand` devuelve `Result<OperationSyncResult>`; orden del pipeline comprobado sobre la composición **real** de la API; `MessageType` único entre todos los `IOutboxMessage`; todo contexto de módulo que mapea `OutboxMessage` lo declara `InsertOnly`.

---

## Checklist de implementación

- [ ] Cada llamada externa clasificada (cat. 1–4) y cada comando clasificado (Online-only / Replayable / re-drive de comando).
- [ ] Tablas `outbox.*` e `infra.IdempotencyRecord` en el contexto de diseño (`ConfigureSharedInfrastructureSchema()`) + migración aplicada por el pipeline.
- [ ] `ApplyOutboxProducer()` en cada contexto de módulo productor (`OutboxMessage` y `ProcessedOperation` como `InsertOnly`); `OutboxDbContext` (worker) único `ReadWrite`; `OutboxOpsDbContext` (API) `ReadOnly` + `InsertOnly` para peticiones de re-drive.
- [ ] Todos esos contextos (y `IdempotencyDbContext`) registrados con `AddWritableDbContext<T>()` (reintentos + `TableAccessGuardInterceptor`); `TableOwnershipValidator` en un test.
- [ ] Contratos `IOutboxMessage`, `OutboxIntent`, `IHasOutboxIntents`, `OperationSyncResult` en `Acme.Shared.Contracts`.
- [ ] Handlers de comando devuelven las intenciones en el valor del `Result`; ninguno usa `IOutboxWriter`.
- [ ] `AddOutboxProducer<TContext>(moduleAssembly, module)` en la API; sin registro de `IOutboxWriter` sin clave.
- [ ] `AddAcmePipeline(p => … .UseIdempotency() … .UseOutboxEnqueue())`: Observability → Validation → Authorization → Idempotency → Transaction → OutboxEnqueue.
- [ ] Payloads de outbox con referencias, sin blobs, secretos ni PII.
- [ ] WorkerHost: claim con lease reclamable (`Claimed AND ClaimedUntil < now`), transiciones guardadas por `ClaimedBy`, `try/catch` por mensaje, drenaje.
- [ ] Ledger de intentos guardado antes de la llamada externa; intentos huérfanos → `Unknown`.
- [ ] Handlers idempotentes: deduplicación local + clave externa o consulta-antes-de-reintentar; timeouts → `Unknown`.
- [ ] Sin reintentos de Polly en adaptadores entregados por el outbox; timeout acotado.
- [ ] Backoff exponencial con jitter; `MaxAttempts`; aparcado con motivo.
- [ ] `traceparent` guardado al encolar y restaurado en el worker; `ActivitySource` registrado.
- [ ] Health check: vencidos más allá de la ventana, leases caducados, bucle vivo; aparcados → Degraded.
- [ ] Re-drive de efecto: tabla de peticiones, endpoint con `Ops.ReplayAllowance`, consumo en el worker, auditoría en el mensaje.
- [ ] Idempotencia: `Idempotency-Key` validada, `IdempotencyDbContext` propio, índice único, hash solo de negocio y versionado, marca `ProcessedOperation`, decider, guard de autorización real, 409 con `Retry-After`.
- [ ] Purga en un `BackgroundService` aparte y tolerante a fallos; marcas después que sus registros.
- [ ] Orden de despliegue: el worker que conoce un mensaje nuevo **antes** que la API que lo emite.
- [ ] Tests de §11 contra el motor real.

---

## Errores a evitar

- **Lease que nunca caduca.** Reclamar solo filas `Pending`/`RetryScheduled` "con lease vencido" no sirve si al reclamar el estado pasa a `Claimed` y al liberar se borra la marca de tiempo: un worker caído deja sus mensajes en `Claimed` para siempre. El claim debe incluir `Status = 'Claimed' AND ClaimedUntil < now`.
- **Un fallo de escritura aborta el lote.** Sin `try/catch` por mensaje, un error al marcar uno deja el resto reclamado (y con el lease roto, para siempre).
- **Reintentar timeouts de llamadas no idempotentes.** Clasificar el timeout como "transitorio" duplica en el externo; la deduplicación local solo cubre lo ya confirmado.
- **Health check que cuenta mensajes en backoff como pendientes.** Marca "atascado" un worker sano que espera un reintento de varios minutos; cuenta solo los vencidos.
- **Productor sin clave con varios contextos.** El último registro gana y la fila se guarda en otro contexto, en otra transacción: la atomicidad se rompe sin error.
- **Varios contextos `ReadWrite` sobre la tabla de outbox.** Sin acceso declarado, cualquier módulo puede cambiar el estado de un mensaje ajeno; los productores son `InsertOnly`.
- **Dos patrones de encolado.** Si los comandos replayable no pueden llevar intenciones en el resultado y encolan desde el handler, conviven dos caminos y el handler acaba conociendo el outbox. Pon `OutboxIntent` en el ensamblado hoja y las intenciones en `OperationSyncResult`.
- **Finalizar la idempotencia en otro commit sin marca.** Si la API cae entre el commit de negocio y la finalización, la recuperación no sabe que se guardó y re-ejecuta.
- **Hash de toda la petición.** Incluir la clave, el id de dispositivo o marcas de tiempo del cliente rechaza reintentos legítimos; cambiar el serializador entre despliegues también (versiona el hash).
- **Revalidación de autorización como stub.** Devolver la respuesta cacheada a quien conozca la clave expone estado de otro usuario.
- **Evidencia de recuperación incompleta.** Un decider que solo mira el outbox re-ejecuta comandos sin efecto externo que sí se guardaron.
- **Un intento de entrega fallido manda la operación a revisión manual** aunque el outbox siga reintentando; la decisión debe basarse en la marca (se guardó o no), no en el último intento de entrega.
- **Purgar la evidencia antes que el registro.** Borrar outbox, intentos o marcas mientras sigue viva una reserva `InProgress` hace que parezca que "no pasó nada" y se re-ejecuta.
- **Estados que nadie escribe** (`FailedPermanent`, `Cancelled` sin acción de operador) y fallos permanentes mapeados a "veneno": confunden las consultas. Un solo estado `Parked` con motivo.
- **Peticiones de re-drive sin cierre condicional**: con varios workers se procesan dos veces y los contadores se inflan.
- **Una vuelta por intervalo sin drenar**: el rendimiento queda en lote/intervalo aunque haya cola.
- **Reintentos de Polly dentro del adaptador** que entrega el outbox: intentos invisibles para el ledger y backoff duplicado.
- **Constante de cabecera definida y no usada**: un único sitio para la clave (cabecera `Idempotency-Key`), validada en el endpoint.
- **Re-drive de comando que responde "concurrente"** cuando el registro simplemente no estaba finalizado: confunde al operador.
- **Tests de orden del pipeline sobre una colección construida en el test** en vez de sobre la composición real de la API: pasan aunque la API esté mal compuesta.
