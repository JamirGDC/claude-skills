# 08 · Adopción: proyecto desde cero o migración incremental

Cómo llevar esta arquitectura a un proyecto concreto: en qué orden montar las piezas si empiezas de cero, y cómo introducirla poco a poco en un backend .NET existente sin pararlo ni reescribirlo.

Léelo **antes de escribir código**, justo después de `SKILL.md`. Te dice qué nivel adoptar y qué ficheros de referencia leer en cada paso.

## Contenido

1. [Elegir el nivel](#1-elegir-el-nivel)
2. [Preguntas que hay que responder antes de empezar](#2-preguntas-antes-de-empezar)
3. [Camino A: proyecto desde cero](#3-camino-a-proyecto-desde-cero)
4. [Camino B: migración incremental de un proyecto existente](#4-camino-b-migración-incremental)
5. [Diagnóstico del proyecto existente](#5-diagnóstico-del-proyecto-existente)
6. [Coexistencia: código viejo y pipeline nuevo en la misma aplicación](#6-coexistencia)
7. [Migrar un flujo: receta paso a paso](#7-migrar-un-flujo-receta)
8. [Migrar la base de datos existente](#8-migrar-la-base-de-datos-existente)
9. [Subir de nivel más adelante](#9-subir-de-nivel-más-adelante)
10. [Checklist de implementación](#checklist-de-implementación)
11. [Errores a evitar](#errores-a-evitar)

---

## 1. Elegir el nivel

No todo proyecto necesita todo. Empieza por el nivel más bajo que cubra lo que el proyecto **ya necesita hoy**; subir después es barato porque cada nivel se monta sobre el anterior sin cambiarlo.

| Nivel | Qué incluye | Adóptalo cuando… |
|---|---|---|
| **1 – Base** | Dispatcher propio + pipeline (Observability, Validation, Authorization, Transaction), `Result`/`Error` → ProblemDetails, repositorios que no guardan + specifications, Unit of Work, auditoría, minimal APIs por módulo, logging/tracing, tests de arquitectura básicos, orchestrators donde aporten | Siempre. Cualquier API con más de un puñado de endpoints. |
| **2 – Módulos** | Monolito modular: un proyecto por módulo, un `DbContext` por módulo, **un solo escritor por tabla**, puertos entre módulos, módulos de flujo vs servicio compartido, tests de arquitectura de módulos | Hay varias áreas de negocio que crecen por separado, varios equipos, o se prevé sacar alguna parte a otro servicio. |
| **3 – Avanzado** | Outbox transaccional + WorkerHost, idempotencia y replay de comandos, re-drive operativo | Hay efectos sobre sistemas externos (ERP, gestor documental, correo, colas) que no pueden perderse ni duplicarse, o clientes que reintentan (móviles offline, agentes, integraciones). |

Señales de que **no** hace falta un nivel:
- Nivel 2: un solo dominio pequeño, un equipo, una base de datos sin tablas compartidas con otros sistemas → monolito con capas (Nivel 1) en un único proyecto de Application.
- Nivel 3: no llamas a nada externo desde los comandos, o si falla da igual reintentarlo a mano → no montes outbox. Si algún comando concreto debe ser idempotente, puedes adoptar **solo** la idempotencia.

---

## 2. Preguntas antes de empezar

Respóndelas (pregunta al usuario lo que no se pueda deducir del repositorio):

1. **Base de datos**: ¿SQL Server, PostgreSQL, otra? ¿Es nueva o existe ya (y la comparte con otros sistemas)?
   - Los ejemplos de la skill usan SQL Server. Para PostgreSQL cambian el proveedor de EF (`UseNpgsql`), los códigos de error de clave duplicada (`23505`) y el bloqueo de filas del worker de outbox (`FOR UPDATE SKIP LOCKED` en vez de `READPAST/UPDLOCK`).
2. **Autenticación**: ¿proveedor OIDC (Entra ID, Auth0, Keycloak…), API keys, nada aún?
3. **Efectos externos**: ¿los comandos llaman a sistemas externos? ¿qué pasa si una llamada se pierde o se duplica?
4. **Clientes que reintentan**: ¿hay apps offline, agentes o integraciones que reenvían peticiones?
5. **Áreas de negocio**: ¿cuántas, y qué tablas escribe cada una?
6. **Despliegue**: ¿contenedores, IIS, Kubernetes? ¿se puede tener un proceso worker aparte?
7. **Restricciones de licencias**: la skill evita MediatR, FluentAssertions y AutoMapper (licencias comerciales). Confirma si el proyecto tiene otras restricciones.
8. **Versión de .NET**: la skill está escrita para .NET 10 y funciona desde .NET 8 (algunas APIs como `Guid.CreateVersion7()` o los filtros con nombre de EF 10 tienen alternativa indicada en cada fichero).

Con las respuestas, elige nivel (§1) y camino (A o B).

---

## 3. Camino A: proyecto desde cero

Orden recomendado. Cada paso deja la solución compilando y con tests en verde.

### Paso 1 · Esqueleto de la solución (Nivel 1)
Lee `01-arquitectura-y-modulos.md` §estructura y §convenciones.
- `Directory.Build.props` (nullable, warnings as errors, analizadores) y `Directory.Packages.props` (gestión central de paquetes).
- Proyectos `Acme.Shared.Contracts` (Result, Error), `Acme.Shared.Application` (dispatcher), `Acme.Shared.Application.Behaviors`, `Acme.Shared.Persistence` (puertos), `Acme.Shared.Persistence.EntityFramework`, `Acme.Shared.Api`, `Acme.ServiceDefaults`, `Acme.Api`.
- Si es Nivel 2: además `src/Modules/` vacío.
- Proyecto de tests de arquitectura vacío.

### Paso 2 · Result, errores y su mapeo HTTP
`02-dispatcher-y-pipeline.md` §Result y `01-arquitectura-y-modulos.md` §errores.
- `Result`, `Result<T>`, `Error`, `ErrorType`.
- Mapeo `Result` → ProblemDetails (RFC 9457) y manejador global de excepciones.

### Paso 3 · Dispatcher y pipeline
`02-dispatcher-y-pipeline.md`.
- Contratos (`ICommand`, `IQuery`, handlers, `IPipelineBehavior`), dispatcher, registro por escaneo.
- Behaviors en este orden: Observability → Validation → Authorization → Transaction. (Idempotency y OutboxEnqueue llegan en Nivel 3, en su sitio de la cadena.)
- Tests del dispatcher y de cada behavior.

### Paso 4 · Persistencia
`03-persistencia-y-unit-of-work.md`.
- Puertos (`IRepository<T>`, `IReadRepository<T>`, `IUnitOfWork`), `EfRepository<T>`, `EfUnitOfWork`, `AddEfPersistence<TContext>()`.
- Interceptores de auditoría (y soft delete si se usa) **conectados** en `AddDbContext`.
- `EnableRetryOnFailure`.
- Estrategia de migraciones y comprobación de cambios pendientes en CI.

### Paso 5 · Primer módulo de punta a punta
`05-modulo-de-ejemplo-y-composicion.md`.
- Copia la forma del módulo `Orders`: entidad, comando + validador + handler, query + specification, endpoints, registro.
- Composición en `Program.cs` en el orden indicado.
- Si el flujo tiene varios pasos: `07-orchestrators.md`.

### Paso 6 · Tests y reglas de arquitectura
`06-testing-y-reglas-de-arquitectura.md`.
- Tests de handler, de integración (WebApplicationFactory + Testcontainers) y reglas de arquitectura del nivel elegido.
- A partir de aquí, **cada módulo nuevo** se añade siguiendo la checklist "Añadir un módulo" de `05-…`.

### Paso 7 · Observabilidad y despliegue
`01-arquitectura-y-modulos.md` §observabilidad y §despliegue.
- OpenTelemetry, correlation id, health checks, validación de configuración al arrancar, AppHost de Aspire para local.

### Paso 8 (Nivel 3) · Outbox, WorkerHost e idempotencia
`04-outbox-e-idempotencia.md`. Solo cuando aparezca el primer efecto externo o el primer cliente que reintenta.

---

## 4. Camino B: migración incremental

Principio: **estrangular por flujos, no por capas.** No se reescribe "la capa de datos" ni "todos los servicios": se elige un flujo de negocio, se reimplementa con el pipeline nuevo, se enruta el tráfico a la versión nueva y se borra la vieja. El resto de la aplicación sigue funcionando como siempre.

Fases:

| Fase | Objetivo | Resultado |
|---|---|---|
| 0 · Red de seguridad | Tests de caracterización de los flujos que se van a tocar (entrada → salida y estado en BD). | Se puede refactorizar sin miedo. |
| 1 · Cimientos en paralelo | Añadir los proyectos Shared (Contracts, Application, Behaviors, Persistence) **sin tocar nada existente**. Registrar el dispatcher y el pipeline en el host. | Conviven el código viejo y el nuevo. Nada usa todavía el nuevo. |
| 2 · Unit of Work compatible | Hacer que el contexto de EF existente funcione con el pipeline (ver §6). | El pipeline puede guardar sobre la misma base de datos. |
| 3 · Primer flujo | Migrar un flujo pequeño de escritura con la receta de §7. | Un endpoint ya pasa por el pipeline. |
| 4 · Flujo a flujo | Repetir §7. Prioriza flujos con bugs de transacciones o mucha lógica duplicada. | El código viejo se va vaciando. |
| 5 · Módulos (si Nivel 2) | Agrupar los flujos migrados por área en proyectos de módulo; partir el `DbContext` cuando cada área tenga sus tablas claras (mapa de propiedad de tablas). | Monolito modular. |
| 6 · Limpieza | Borrar servicios genéricos vacíos, el Unit of Work antiguo y las reglas de arquitectura "temporales". | Una sola forma de hacer las cosas. |

Cada fase se puede desplegar a producción por separado.

---

## 5. Diagnóstico del proyecto existente

Antes de la fase 1, busca estos patrones porque condicionan la coexistencia:

| Patrón en el código viejo | Riesgo | Qué hacer |
|---|---|---|
| Unit of Work que **abre la transacción en el constructor** | Todas las peticiones, incluso lecturas, abren transacción; tras el primer `Commit()` las siguientes escrituras van sin transacción. | Fase 2: sustituir por el UoW nuevo **sin transacción en el constructor**. El código viejo que llama a `Commit()` sigue funcionando (§6.2). |
| Servicios genéricos `Insert()/Update()/Delete()` que **guardan cada uno** | Varias llamadas en una petición = varios commits = sin atomicidad. | Los flujos migrados usan repositorios que no guardan + pipeline. Los viejos se dejan como están hasta migrarlos. |
| Variantes `XxxNoCommit()` + un `Commit()` final | Es el patrón correcto a mano. | Al migrar, los `NoCommit` se convierten en llamadas a repositorio/entidad y el `Commit()` desaparece (lo hace el pipeline). |
| **Dos registros del mismo `DbContext`** (por ejemplo `AddDbContext<Ctx>` y además `AddScoped<IContext, Ctx>`) | Dos instancias distintas por petición; lo que una ve, la otra no; transacciones que no cubren todo. | Arreglar **antes** de nada: un único registro y alias (`AddScoped<IContext>(sp => sp.GetRequiredService<Ctx>())`). |
| Todo síncrono (`SaveChanges`, `ToList`) | Bloquea hilos; el pipeline nuevo es asíncrono. | Los flujos migrados son async. El código viejo síncrono puede convivir. |
| Override de `SaveChanges` con reflexión para fechas/auditoría | Solo cubre la variante síncrona, o duplica lógica con los interceptores. | Pasar la lógica a un `SaveChangesInterceptor` (cubre ambas variantes) y quitar el override. |
| `throw ex;` | Pierde la traza. | `throw;`. |
| Excepciones para errores de negocio | El cliente recibe 500. | Los flujos migrados devuelven `Result`. Un middleware traduce las excepciones viejas mientras convivan. |
| Mapeadores con licencia (AutoMapper ≥ 15, MediatR ≥ 13) | Coste de licencia. | Mapeo manual o generado (Mapperly) en los flujos nuevos. |

---

## 6. Coexistencia

### 6.1 Un solo `DbContext` por petición

El pipeline nuevo y el código viejo **deben compartir la misma instancia** del `DbContext` en cada petición. Si no, un flujo nuevo no ve lo que el viejo dejó pendiente y viceversa.

```csharp
// Program.cs del proyecto existente
builder.Services.AddDbContext<LegacyDbContext>((sp, options) => options
    .UseSqlServer(connectionString, sql => sql.EnableRetryOnFailure())
    .AddInterceptors(sp.GetRequiredService<AuditingInterceptor>()));

// Old abstraction → SAME instance (alias, not a second registration)
builder.Services.AddScoped<ILegacyContext>(sp => sp.GetRequiredService<LegacyDbContext>());

// New persistence on top of the same context
builder.Services.AddEfPersistence<LegacyDbContext>();
```

### 6.2 Unit of Work de transición

El código viejo espera un `IUnitOfWork` antiguo con `Commit()`. En la fase 2 se sustituye su implementación por un adaptador que **no abre transacción en el constructor** y delega en el UoW nuevo:

```csharp
// Implements the OLD interface so legacy services keep compiling.
internal sealed class LegacyUnitOfWorkAdapter(
    LegacyDbContext context,
    [FromKeyedServices(typeof(LegacyDbContext))] IUnitOfWork unitOfWork) : ILegacyUnitOfWork
{
    public ILegacyContext Db => context;

    // Legacy code calls Commit() after its own changes. No constructor transaction anymore:
    // each Commit() is a single SaveChanges, which EF already runs in its own transaction.
    public int Commit() => unitOfWork.SaveChangesAsync().GetAwaiter().GetResult();

    public bool HasTransaction => false;
}
```

```csharp
builder.Services.AddScoped<ILegacyUnitOfWork, LegacyUnitOfWorkAdapter>();
```

> El `.GetAwaiter().GetResult()` es aceptable solo como puente temporal porque el código viejo es síncrono. Desaparece cuando el último servicio viejo se migra.

Qué cambia para el código viejo: antes todo lo que ocurría en la petición iba en una transacción abierta en el constructor (y tras el primer `Commit()`, nada). Ahora cada `Commit()` es atómico por sí mismo. Los servicios viejos que hacían **un** `Commit()` al final (patrón `NoCommit` + `Commit`) se comportan igual. Los que hacían **varios** ya no eran atómicos antes (tras el primer commit no había transacción); si alguno lo necesita, es candidato prioritario a migrar.

### 6.3 No mezclar en la misma petición

Una petición pasa **o** por un endpoint viejo (controlador → servicio viejo) **o** por uno nuevo (endpoint → dispatcher → pipeline). No llames a servicios viejos que guardan desde un handler nuevo: el servicio guardaría a mitad del comando. Si un handler nuevo necesita lógica vieja:
- si es solo lectura, llámala sin problema;
- si escribe, migra primero esa lógica a un orchestrator (`07-orchestrators.md`) y haz que el servicio viejo también llame al orchestrator.

Regla de arquitectura temporal (en `06-testing-y-reglas-de-arquitectura.md` se explica cómo escribirla): los handlers nuevos no pueden depender de `ILegacyUnitOfWork` ni de servicios viejos marcados como "que guardan".

### 6.4 Rutas y contrato HTTP

Para no romper clientes:
- Si la ruta existe, el endpoint nuevo **reemplaza** al controlador viejo en la misma ruta y con el mismo contrato (mismos DTO, mismos códigos). Los tests de caracterización de la fase 0 lo garantizan.
- Si el contrato cambia, el endpoint nuevo va en `/v2/...` y el viejo se marca obsoleto.
- El formato de errores nuevo (ProblemDetails) puede ser distinto del viejo: decide si los endpoints migrados lo adoptan ya o tras un cambio de versión.

---

## 7. Migrar un flujo: receta

Ejemplo: "aprobar propuestas" en un servicio viejo con `Approve(ids)` que hace varios `XxxNoCommit()` y un `Commit()`.

1. **Caracterizar.** Test de integración que llama al endpoint viejo y comprueba respuesta y estado en BD (incluida la auditoría).
2. **Comando.** `ApproveProposalsCommand(IReadOnlyList<Guid> ProposalIds, string Comment) : ICommand<Result>` + validador con las comprobaciones de entrada que hacía el servicio.
3. **Reglas a la entidad.** Las comprobaciones de estado (`if (proposal.Status != Pending) …`) pasan a métodos de la entidad (`proposal.Approve(by, comment)`) que devuelven `Result` o lanzan solo si se viola un invariante imposible.
4. **Orchestrator si hay varios pasos** (aprobar + registrar auditoría + notificar): `ApproveProposalsOrchestrator`. La notificación externa, si existe, pasa a ser una **intención de outbox** (Nivel 3) o se deja fuera del comando.
5. **Handler fino** que llama al orchestrator. Sin `Commit()`: guarda el `TransactionBehavior`.
6. **Endpoint** nuevo en la misma ruta, que sustituye al del controlador viejo.
7. **Pasar los tests de caracterización** contra el endpoint nuevo. Añadir tests de handler y del caso de fallo (Result fallido → nada guardado).
8. **Borrar** el método viejo del servicio (y el servicio si se queda vacío).
9. **Reglas de arquitectura**: añadir el flujo a las reglas del módulo cuando exista.

---

## 8. Migrar la base de datos existente

Detalle en `03-persistencia-y-unit-of-work.md` §migraciones. Resumen para proyectos existentes:

- **No regeneres el esquema.** Crea una migración **baseline** con `Up()`/`Down()` vacíos que represente el esquema actual, y aplícala marcándola como ya ejecutada (`__EFMigrationsHistory`). A partir de ahí, migraciones normales.
- Tablas que existen pero **no son de esta aplicación** (de otro sistema): mapéalas con `ExcludeFromMigrations()` y solo lectura.
- Vistas: entidades sin clave (`HasNoKey().ToView(...)`).
- Haz el **mapa de propiedad de tablas** (plantilla en `03-…`) antes de partir el `DbContext` en módulos: cada tabla tiene exactamente un módulo escritor.
- Nunca `Database.Migrate()` al arrancar en producción: las migraciones se aplican en el despliegue con un script idempotente (`dotnet ef migrations script --idempotent`) o un bundle.

---

## 9. Subir de nivel más adelante

**De 1 a 2 (partir en módulos):**
1. Mapa de propiedad de tablas: qué área escribe cada tabla.
2. Crear un proyecto por módulo y mover los flujos ya migrados de esa área.
3. Un `DbContext` por módulo con solo sus `DbSet` de escritura; lo que lee de otros módulos va por puertos de lectura.
4. `AddEfPersistence<ModuloDbContext>()` por módulo; la guarda de "un escritor por tabla" detecta conflictos al arrancar.
5. Activar las reglas de arquitectura de módulos.

**De 2 a 3 (outbox e idempotencia):**
1. Identificar los efectos externos que hoy se hacen dentro de la petición.
2. Añadir la tabla de outbox al contexto del módulo que produce el efecto, el `OutboxEnqueueBehavior` (el más interno) y el WorkerHost.
3. Convertir cada llamada externa en una intención de outbox + un handler en el worker.
4. Para clientes que reintentan: marcar los comandos como replayable y añadir el `IdempotencyBehavior` (antes del `TransactionBehavior`) con su propio contexto.

---

## Checklist de implementación

- [ ] Nivel elegido y justificado con las preguntas de §2.
- [ ] Camino A: pasos 1-7 (y 8 si Nivel 3) completados en orden, con tests en verde en cada paso.
- [ ] Camino B: diagnóstico de §5 hecho y problemas bloqueantes (doble `DbContext`, UoW con transacción en el constructor) resueltos antes del primer flujo.
- [ ] Camino B: un único `DbContext` por petición compartido por código viejo y nuevo.
- [ ] Camino B: cada flujo migrado tiene tests de caracterización y su código viejo se ha borrado.
- [ ] Ningún handler nuevo llama a código viejo que guarda.
- [ ] Baseline de migraciones creada para la base de datos existente; sin `Migrate()` al arrancar en producción.
- [ ] Reglas de arquitectura del nivel activo en CI.

## Errores a evitar

- **Migrar por capas** ("primero todos los repositorios, luego todos los servicios"): durante meses nada funciona de la forma nueva y todo está a medias. Migra por flujos.
- **Dejar dos instancias del `DbContext`** por petición durante la coexistencia: los flujos nuevos y viejos no se ven entre sí.
- **Llamar desde un handler nuevo a un servicio viejo que guarda**: rompe el commit único del pipeline.
- **Mantener la transacción abierta en el constructor del UoW viejo** "por compatibilidad": todas las lecturas abren transacción y el pipeline nuevo no controla cuándo se confirma.
- **Regenerar el esquema** de una base de datos existente con una migración inicial real: intentará crear tablas que ya existen.
- **Adoptar el Nivel 3 "por si acaso"**: outbox, worker e idempotencia tienen coste operativo (tablas, procesos, re-drive). Solo cuando haya un efecto externo o un cliente que reintente.
- **Saltarse los tests de caracterización** porque "el flujo es sencillo": son la única prueba de que el endpoint nuevo se comporta igual que el viejo.
