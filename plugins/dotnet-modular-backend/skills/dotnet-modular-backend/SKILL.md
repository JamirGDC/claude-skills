---
name: dotnet-modular-backend
description: Arquitectura completa para backends .NET (ASP.NET Core + EF Core) basada en un monolito modular con mediador propio (sin MediatR), pipeline de behaviors, Result→ProblemDetails, repositorios con specifications, Unit of Work con commit único en el pipeline, orchestrators, outbox transaccional con WorkerHost, idempotencia/replay y tests de arquitectura. Úsala siempre que el usuario quiera crear un backend o API .NET nuevo, reestructurar o migrar uno existente (capas, servicios genéricos, DataService, UnitOfWork con transacciones a mano), implementar CQRS/commands/queries/handlers sin MediatR, un Unit of Work, un outbox, idempotencia, módulos, Clean Architecture o reglas de arquitectura en .NET, aunque no nombre la skill. También cuando pida "montar la arquitectura de la API nueva", "llevar esta arquitectura a otro proyecto" o revisar si un backend .NET sigue estas reglas.
---

# Backend .NET modular (dispatcher propio, pipeline, outbox)

Esta skill contiene una arquitectura de backend .NET probada en producción, generalizada para cualquier dominio y empresa. Sirve para dos cosas:

1. **Proyecto nuevo**: montar la solución desde cero en el orden correcto.
2. **Proyecto existente**: introducir la arquitectura poco a poco, flujo a flujo, sin parar ni reescribir la aplicación.

Todo el código de ejemplo usa un dominio ficticio (`Acme`, módulos `Orders` y `DocumentArchive`). Al aplicarlo, sustituye `Acme` por el nombre de la solución del usuario y los módulos por su dominio real.

## Ideas centrales (léelas aunque no abras ninguna referencia)

1. **Un comando = un paso por el pipeline = un commit.** Los handlers, orchestrators y repositorios nunca guardan. Guarda el `TransactionBehavior` al final, y solo si el handler devolvió un `Result` correcto.
2. **Fallos de negocio como valores, no excepciones.** `Result`/`Result<T>` con `Error` tipado; el borde HTTP lo traduce a ProblemDetails (RFC 9457). Las excepciones quedan para lo inesperado.
3. **Mediador propio, sin MediatR** (licencia comercial desde v13). Es pequeño: contratos, un dispatcher que encadena behaviors y registro por escaneo.
4. **Orden fijo del pipeline:** Observability → Validation → Authorization → Idempotency → Transaction → OutboxEnqueue. Cada posición tiene un motivo (ver `02`).
5. **Un escritor por tabla.** Cada tabla la escribe exactamente un módulo/`DbContext`. Los demás leen por puertos. Se comprueba al arrancar y en tests.
6. **Los efectos externos no ocurren dentro de la petición.** El comando declara una intención; el outbox la guarda en el mismo commit y un WorkerHost la ejecuta con reintentos. Nada se pierde y nada se duplica.
7. **Los comandos no despachan comandos.** La lógica compartida va en orchestrators del módulo (ver `07`).
8. **Las reglas se hacen cumplir con código**: tests de arquitectura por reflexión y guardas al arrancar, no solo revisión manual.

## Niveles de adopción

| Nivel | Contenido | Cuándo |
|---|---|---|
| **1 – Base** | Dispatcher + pipeline, Result→ProblemDetails, repositorios + specifications, Unit of Work, auditoría, minimal APIs, observabilidad, orchestrators, tests de arquitectura básicos | Siempre |
| **2 – Módulos** | Monolito modular, `DbContext` por módulo, un escritor por tabla, puertos entre módulos, tests de módulos | Varias áreas de negocio que crecen por separado |
| **3 – Avanzado** | Outbox + WorkerHost, idempotencia/replay, re-drive operativo | Efectos sobre sistemas externos o clientes que reintentan |

Elige el nivel más bajo que cubra lo que el proyecto necesita **hoy**; los niveles se suman sin rehacer los anteriores. Criterios detallados en `references/08-adopcion-y-migracion.md`.

## Cómo trabajar con esta skill

1. **Entiende el proyecto.** Si existe código, inspecciónalo (estructura, `DbContext`, cómo se guarda, cómo se devuelven errores). Responde las preguntas de `08 §2` (base de datos, autenticación, efectos externos, clientes que reintentan, áreas de negocio, despliegue, licencias). Pregunta al usuario solo lo que no puedas deducir.
2. **Elige nivel y camino** (desde cero o migración) con `references/08-adopcion-y-migracion.md` y díselo al usuario en dos líneas antes de escribir código.
3. **Lee solo las referencias del paso en el que estás** (tabla de abajo). Son largas a propósito: contienen el código completo.
4. **Implementa en el orden de `08`**, dejando la solución compilando y con tests en verde en cada paso.
5. **Copia la forma del módulo de ejemplo** (`05`) para cada módulo nuevo; no inventes otra estructura.
6. **Activa las reglas de arquitectura** del nivel elegido (`06`) en cuanto exista el primer módulo.
7. Al terminar cada paso, repasa la checklist del fichero correspondiente.

## Referencias

| Fichero | Contenido | Léelo cuando… |
|---|---|---|
| `references/01-arquitectura-y-modulos.md` | Postura de arquitectura, reglas R-xxx con su porqué, tipos de módulo, estructura de solución y de módulo, grafo de referencias permitido, convenciones, contrato de API, errores→ProblemDetails, observabilidad, despliegue, plantilla de ADR | Diseñas la solución, creas proyectos, decides dónde va algo o defines endpoints/errores |
| `references/02-dispatcher-y-pipeline.md` | Mediador propio completo, mensajes y handlers, `Result`/`Error`, validación, autorización, contexto de petición, cada behavior con su código y su posición | Montas el dispatcher, escribes un handler o un behavior, o tocas el pipeline |
| `references/03-persistencia-y-unit-of-work.md` | Puertos de persistencia, repositorios + specifications, Unit of Work, varios `DbContext`, un escritor por tabla, contextos de solo lectura, auditoría y soft delete, migraciones (incluida base de datos existente), EF vs Dapper | Configuras EF, creas un `DbContext`, repositorios, migraciones o consultas |
| `references/04-outbox-e-idempotencia.md` | Cuándo usar outbox, tabla y escritor, intenciones en el `Result`, WorkerHost (reclamar filas, reintentos, aparcar, re-drive), idempotencia y replay, ejemplo completo `DocumentArchive` | Hay un efecto externo, un worker o clientes que reintentan (Nivel 3) |
| `references/05-modulo-de-ejemplo-y-composicion.md` | Módulo `Orders` de punta a punta, módulo de servicio compartido, `Program.cs` de Api y WorkerHost, AppHost, cómo añadir un módulo | Creas el primer módulo o uno nuevo, o compones el host |
| `references/06-testing-y-reglas-de-arquitectura.md` | Estrategia de tests, dobles escritos a mano, integración con base de datos real, todas las reglas de arquitectura como tests | Escribes tests o activas reglas de arquitectura |
| `references/07-orchestrators.md` | Patrón orchestrator: reglas, cuándo sí y cuándo no, ejemplo completo, uso desde workers, tests | Un flujo tiene varios pasos o su lógica se reutiliza |
| `references/08-adopcion-y-migracion.md` | Elegir nivel, camino desde cero paso a paso, migración incremental (diagnóstico, coexistencia, receta por flujo, base de datos existente), subir de nivel | Siempre al empezar |

## Convenciones rápidas

- **Prosa y documentación** en el idioma del usuario; **código, nombres y comentarios de código** en inglés.
- Nombres: `<Verbo><Concepto>Command`, `<Concepto>Query`, `<…>Handler`, `<…>Validator`, `<…>Spec`, `<Verbo><Concepto>Orchestrator`, `<Modulo>Errors`, `<Modulo>DbContext`.
- Un fichero por tipo público; una carpeta por caso de uso (`Commands/UpsertOrder/`).
- Todo asíncrono con `CancellationToken` hasta la base de datos.
- Ids con `Guid.CreateVersion7()` generados en la entidad (no depender de la base de datos para obtenerlos).
- Paquetes sin licencia comercial: sin MediatR, sin AutoMapper (mapeo manual o Mapperly), assertions con AwesomeAssertions o Shouldly (no FluentAssertions ≥ 8).

## Qué no hacer nunca

- Llamar a `SaveChangesAsync`/`CommitAsync` desde un handler, orchestrator o repositorio.
- Despachar un comando desde otro handler.
- Lanzar excepciones para fallos de negocio.
- Llamar a un sistema externo dentro de un comando cuando el efecto no puede perderse ni duplicarse (usa outbox).
- Registrar el mismo `DbContext` dos veces, o dos `DbContext` que escriban la misma tabla.
- Exponer `DbSet`/`IQueryable`/`DbContext` fuera de la infraestructura de persistencia.
- Ejecutar `Database.Migrate()` al arrancar en producción.
- Dejar una regla solo en un documento: si es importante, tiene un test de arquitectura o una guarda al arrancar.
