# 01 — Arquitectura, módulos, contrato API, errores, observabilidad y despliegue

Este fichero fija la **postura de arquitectura** de un backend .NET organizado como monolito modular: qué reglas
hay (R-001…R-022), qué puertas de calidad (G-01…G-10), cómo se reparten los módulos, cómo se organiza la solución,
qué referencias entre proyectos están permitidas, cómo es el contrato HTTP (incluido el formato de error) y cuál es
la base de observabilidad y despliegue.

**Cuándo leerlo:** antes de crear la solución, antes de añadir un módulo nuevo, cuando dudes de "dónde va esto" o
de si una dependencia está permitida, y cuando definas el formato de errores o la telemetría. El detalle del
mediador está en `02-dispatcher-y-pipeline.md`, la persistencia en `03-persistencia-y-unit-of-work.md`, el outbox
en `04-outbox-e-idempotencia.md`, el módulo completo y los `Program.cs` en `05-modulo-de-ejemplo-y-composicion.md`
y los tests en `06-testing-y-reglas-de-arquitectura.md`.

## Tabla de contenidos

1. [Postura de arquitectura](#1-postura-de-arquitectura)
2. [Niveles de adopción](#2-niveles-de-adopción)
3. [Reglas R-001…R-022](#3-reglas-r-001r-022)
4. [Puertas de calidad G-01…G-10](#4-puertas-de-calidad-g-01g-10)
5. [Taxonomía de módulos](#5-taxonomía-de-módulos)
6. [Estructura de la solución y de cada módulo](#6-estructura-de-la-solución-y-de-cada-módulo)
7. [Grafo de referencias permitido y prohibido](#7-grafo-de-referencias-permitido-y-prohibido)
8. [Convenciones de nombres](#8-convenciones-de-nombres)
9. [Directory.Build.props y gestión central de paquetes](#9-directorybuildprops-y-gestión-central-de-paquetes)
10. [Contrato API](#10-contrato-api)
11. [Errores: Result → ProblemDetails](#11-errores-result--problemdetails)
12. [Observabilidad base](#12-observabilidad-base)
13. [Despliegue y ejecución](#13-despliegue-y-ejecución)
14. [ADRs: decisiones y plantilla](#14-adrs-decisiones-y-plantilla)
15. [Checklist de implementación](#checklist-de-implementación)
16. [Errores a evitar](#errores-a-evitar)

---

## 1. Postura de arquitectura

**Resumen:** un único despliegue HTTP (`Acme.Api`, raíz de composición fina) más un único proceso secundario
sancionado (`Acme.WorkerHost`, procesa el outbox), ambos sobre **una sola base de datos SQL Server**. El código de
negocio vive en **módulos**: un `.csproj` por módulo con carpetas `Domain/ Application/ Infrastructure/ Api/`, y la
dirección de capas se hace cumplir con tests de arquitectura por reflexión. Cada operación HTTP es un **comando o
consulta tipado** que pasa por un **mediador propio** (`IDispatcher`; los endpoints usan su cara mínima `ISender`) con pipeline fijo. Los handlers devuelven
`Result`/`Result<T>`; la capa HTTP compartida lo traduce a **ProblemDetails RFC 9457** con una única taxonomía de
`type`. Minimal APIs, versionado por segmento de URL, un documento OpenAPI por módulo. Observabilidad
OpenTelemetry detrás de puertos (`IAppLogger<T>`, `ITracer`, `IMetrics`), `X-Correlation-Id` en todas las
respuestas, exportadores configurables. Orquestación local con .NET Aspire.

Principios (cada regla de la sección 3 deriva de uno de ellos):

| # | Principio | Consecuencia práctica |
|---|---|---|
| P1 | **Un despliegue, una BD** | Sin microservicios. Los límites entre módulos dejan abierta la posibilidad de extraer servicios más adelante. |
| P2 | **Propiedad explícita** | Cada tabla tiene un solo escritor. Las escrituras entre módulos van por puertos. |
| P3 | **Testabilidad** | El dominio no depende de infraestructura y los handlers solo dependen de puertos. |
| P4 | **Host fino** | La raíz de composición solo compone. Todo lo HTTP vive en `Acme.Shared.Api`. |
| P5 | **Todo lo que muta pasa por el pipeline** | Validación, transacción, idempotencia y telemetría salen gratis y de forma uniforme. |
| P6 | **Fallar rápido** | La configuración se valida al arrancar y no hay *fallbacks* silenciosos. |
| P7 | **Límites verificados por máquina** | Hay tests de arquitectura; no basta con la revisión de código. |
| P8 | **Primero un slice de referencia** | Una forma nueva se valida en un slice antes de replicarla. |
| P9 | **Equivalencia de comportamiento** (solo si migras un sistema legado) | Primero se preserva el comportamiento y después se mejora el contrato. |

**Clean Architecture por módulo.** Dentro de cada módulo la dirección es `Api → Infrastructure → Application → Domain`.
`Domain` no conoce a nadie. `Application` orquesta mediante puertos y no toca EF Core. `Infrastructure` implementa
persistencia, clientes HTTP y adaptadores. `Api` mapea endpoints y llama a la extensión de registro de su `Infrastructure`.

**DDD táctico solo donde hay invariantes.** Usa agregados ricos cuando haya transiciones de estado e invariantes que
proteger (por ejemplo, `Order` con líneas, estados y totales). El estilo *transaction script* vale para flujos
procedimentales y los modelos anémicos para datos de referencia o de solo lectura. **No fuerces agregados falsos
sobre CRUD.**

Alternativas descartadas a nivel raíz:

- **N capas clásico / lift-and-shift:** mantiene el acoplamiento dominio↔EF y garantiza una segunda modernización.
- **CQRS completo por módulo** (almacenes de lectura separados más bus de eventos en proceso): duplica handlers sin
  que exista una asimetría lectura/escritura real. Se puede adoptar después en un módulo concreto.
- **Slices verticales planos sin capas:** el acoplamiento entre dominios acaba oculto y los invariantes se quedan sin sitio.
- **Microservicios:** una BD compartida con FKs, sin equipos por dominio y con un coste operativo (malla, sagas,
  trazas distribuidas) desproporcionado.

No son objetivos: eventos de dominio o bus de eventos (hasta que aparezca un caso asíncrono real), DDD en todas
partes ni ejecución externa *exactly-once*.

---

## 2. Niveles de adopción

| Nivel | Cuándo | Incluye (en este fichero) |
|---|---|---|
| **Nivel 1 – Base** | Siempre | Host fino, `IModule`, Minimal APIs versionadas, `Result`→ProblemDetails, correlación, puertos de observabilidad, validación de arranque, health checks y tests de capas. |
| **Nivel 2 – Módulos** | El dominio crece y hay varios equipos o áreas | Monolito modular, un `DbContext` por módulo, un escritor por tabla, puertos en `Shared.Contracts`, tests de aislamiento de módulos y OpenAPI por módulo. |
| **Nivel 3 – Avanzado** | Hay efectos externos o clientes que reintentan | `Acme.WorkerHost`, outbox, idempotencia/replay y re-drive (detalle en `04-outbox-e-idempotencia.md`). |

---

## 3. Reglas R-001…R-022

Severidad: **BLOQUEANTE** (no se mergea), **OBLIGATORIA** (se cumple o se registra una desviación aprobada),
**GUÍA** (comportamiento esperado por defecto).

### R-001 — Un despliegue API + un worker sancionado, una sola BD · BLOQUEANTE · Nivel 2 (worker: Nivel 3)
- **Qué:** el backend es un único monolito modular sobre una única BD física. El único segundo proceso permitido es
  `Acme.WorkerHost`. Comparte la misma BD, no tiene frontera de datos propia, y el comportamiento de cada slice
  dentro del worker es un *handler de mensaje*, nunca un despliegue aparte.
- **Por qué:** las FKs entre áreas impiden partir la BD y la simplicidad operativa pesa más. El worker se extrae
  solo porque el procesamiento de efectos externos necesita reiniciarse, redesplegarse y escalar de forma independiente.
- **Cómo se cumple:** solo se puede cambiar modificando un ADR. Lo revisa G-06.

### R-002 — Un escritor por tabla · BLOQUEANTE · Nivel 2
- **Qué:** cada tabla física la escribe exactamente un módulo. Los demás solo tienen proyecciones de lectura.
- **Por qué:** evita corrupciones cruzadas y hace trazable quién protege cada invariante.
- **Cómo se cumple:** mapa de propiedad de tablas (sección 5.5), G-02 y el `DbContext` agregado de diseño, que
  hace aflorar configuraciones duplicadas (ver `03-persistencia-y-unit-of-work.md`).

### R-003 — Sin `DbContext` en handlers · OBLIGATORIA · Nivel 1
- **Qué:** los handlers consumen repositorios, specifications, puertos de consulta o ejecutores SQL; nunca un `DbContext`.
- **Por qué:** testabilidad y EF confinado a Infrastructure.
- **Cómo se cumple:** test de capas: el namespace `...Application` no puede referenciar `Microsoft.EntityFrameworkCore`.

### R-004 — `IQueryable` no sale de Infrastructure · OBLIGATORIA · Nivel 1
- **Qué:** `IQueryable` es un mecanismo de composición, no un contrato. Ningún puerto de Application o Domain lo expone.
- **Por qué:** una composición de consultas que se filtra a otras capas genera SQL imprevisible y acopla a EF.
- **Cómo se cumple:** revisión, test de capas y specifications (Ardalis.Specification). El `IUnitOfWork` tampoco
  expone `IQueryable` (ver `03-persistencia-y-unit-of-work.md`).

### R-005 — SQL crudo solo vía puertos ejecutores; SDKs de infraestructura fuera de los módulos · OBLIGATORIA · Nivel 1
- **Qué:** el SQL crudo pasa por `ISqlQueryExecutor<TContext>` / `ISqlCommandExecutor<TContext>`. Ningún módulo
  referencia Dapper ni SDKs de exportadores de telemetría (Sentry, Azure Monitor, exportadores OTel). Las
  implementaciones concretas se conectan desde la raíz de composición.
- **Por qué:** se puede cambiar la librería de datos o el backend de telemetría sin tocar módulos.
- **Cómo se cumple:** tests sobre `Assembly.GetReferencedAssemblies()`. Las extensiones usadas dentro de los cuerpos
  de método no aparecen en las firmas, así que se comprueba el grafo de ensamblados.

### R-006 — Toda mutación HTTP pasa por el dispatcher · BLOQUEANTE · Nivel 1
- **Qué:** toda operación HTTP que cambia estado se despacha como comando por `ISender` (cara mínima de `IDispatcher`). **Sin excepciones.**
- **Por qué:** validación, transacción, idempotencia y telemetría uniformes, sin código repetido en cada handler.
- **Cómo se cumple:** G-03 y revisión. Un endpoint solo hace "extraer → `SendAsync` → `ToHttpResult()`".

### R-007 — Host fino; lo HTTP en `Acme.Shared.Api` · OBLIGATORIA · Nivel 1
- **Qué:** `Acme.Api/Program.cs` solo registra servicios, middleware y módulos. El mapeo de resultados, filtros,
  manejadores de excepciones y cabeceras vive en `Acme.Shared.Api`.
- **Por qué:** la lógica de negocio no se cuela en la puerta de entrada y el comportamiento HTTP es idéntico en todos los módulos.
- **Cómo se cumple:** revisión y la costura `IModule`. Ningún endpoint captura ni mapea excepciones por su cuenta.

### R-008 — Equivalencia de comportamiento primero · OBLIGATORIA (solo en migraciones) · Nivel 1
- **Qué:** si sustituyes un sistema existente, cada slice conserva primero las respuestas, los códigos de estado y
  los datos del original para la misma entrada. Toda mejora de contrato posterior se documenta.
- **Por qué:** los clientes existentes dependen del contrato.
- **Cómo se cumple:** G-01, con inventario del comportamiento legado, tests de equivalencia y diff de contrato.

### R-009 — Observabilidad en cada slice · OBLIGATORIA · Nivel 1
- **Qué:** cada slice tiene logs estructurados, trazas y métricas a través de los puertos compartidos y de
  `ObservabilityPipelineBehavior`, y la respuesta devuelve `X-Correlation-Id`.
- **Por qué:** diagnóstico de incidencias y evidencia de equivalencia.
- **Cómo se cumple:** G-05. El behavior lo da gratis y los smoke tests comprueban la cabecera.

### R-010 — Nada de migraciones automáticas en producción · BLOQUEANTE · Nivel 1
- **Qué:** las migraciones EF se aplican con pasos controlados del pipeline de despliegue y nunca en el arranque
  de TEST ni de PROD.
- **Por qué:** evita cambios destructivos sin revisar y carreras entre varias instancias.
- **Cómo se cumple:** G-06, puerta de *drift* en CI (G-09) y comentario explícito en ambos `Program.cs`.

### R-011 — Distinguir finalización local de externa · BLOQUEANTE · Nivel 3
- **Qué:** nada se marca como completado mientras haya una reconciliación externa obligatoria (ERP externo,
  gestor documental externo) pendiente o fallida.
- **Por qué:** con efectos asíncronos, el estado que ve el usuario tiene que ser veraz.
- **Cómo se cumple:** G-04. Ver `04-outbox-e-idempotencia.md`.

### R-012 — Outbox para efectos posteriores al commit · OBLIGATORIA · Nivel 3
- **Qué:** los efectos externos posteriores al commit se persisten como mensajes de outbox (adaptadores tipados) en
  la misma transacción del negocio. Las llamadas autoritativas previas al commit siguen siendo síncronas.
- **Por qué:** se elimina el *fire-and-forget* y se consigue entrega *at-least-once* con reintento y *parking*.
- **Cómo se cumple:** G-04. Los tests verifican que un módulo solo usa el puerto productor `IOutboxWriter` y nunca el
  consumidor `IOutboxStore`, y que el behavior de encolado es el más interno.

### R-013 — `operationId` en comandos reintentables · OBLIGATORIA · Nivel 3
- **Qué:** un comando *Replayable* lleva un `operationId` estable del cliente (cabecera `X-Operation-Id`), y
  `IdempotencyBehavior` deduplica antes de cualquier mutación. El `operationId` viaja hasta el outbox. Los comandos
  *OnlineOnly* están exentos.
- **Por qué:** los clientes offline o que reintentan no deben duplicar efectos.
- **Cómo se cumple:** G-03 y un test que comprueba que el behavior está registrado y va antes de la transacción.

### R-014 — Migración de consultas por niveles de riesgo · GUÍA · Nivel 2
- **Qué:** cada consulta se inventaría y se le asigna su vía: repositorio por id, specification, puerto de consulta
  específico o ejecutor SQL.
- **Por qué:** evita reescrituras LINQ improvisadas que cambian el resultado.
- **Cómo se cumple:** blueprint del slice y checklist de release. Ver `03-persistencia-y-unit-of-work.md`.

### R-015 — Escrituras en libros compartidos vía capacidades de intención · OBLIGATORIA · Nivel 2
- **Qué:** si varias áreas comparten un "libro" de tablas (cabecera/líneas/detalle de documentos), las escrituras
  canónicas pasan por un módulo dueño que expone **capacidades con intención** (`CreateShipmentDocument`,
  `RecordPickedItem`), no CRUD genérico ni duplicación por flujo.
- **Por qué:** cuando no se puede dar la propiedad a un único agregado, sí se puede dar la escritura a un único módulo.
- **Cómo se cumple:** G-02.

### R-016 — Reservada (renderizado de documentos) · fuera del alcance de esta skill.

### R-017 — Activación incremental de la autorización · OBLIGATORIA · Nivel 1
- **Qué:** la autenticación está activa en todas partes. La autorización por permisos de negocio se activa ámbito a
  ámbito (primero un módulo de referencia) y se considera diferida en el resto hasta activarla explícitamente.
- **Por qué:** se valida el patrón en un slice antes de extenderlo (ver R-020).
- **Cómo se cumple:** G-07. Detalle técnico en `02-dispatcher-y-pipeline.md`.

### R-018 — Hallazgos etiquetados con confianza · OBLIGATORIA (gobernanza) · Nivel 1
- **Qué:** en revisiones y ADRs, cada hallazgo indica tipo (HECHO, INFERENCIA, SUPUESTO, DESCONOCIDO o
  CONFLICTO) y confianza (ALTA, MEDIA o BAJA).
- **Por qué:** honestidad sobre la evidencia; ninguna inferencia se presenta como hecho.
- **Cómo se cumple:** proceso de revisión.

### R-019 — Un proyecto por módulo; capas verificadas por tests · OBLIGATORIA · Nivel 2
- **Qué:** cada módulo es un solo `.csproj` con carpetas de capa. Un módulo nuevo supone un proyecto y una línea en
  `AcmeModules`. El test de capas lo cubre automáticamente.
- **Por qué:** menos proyectos, builds más rápidos y menos ceremonia, sin perder la verificación de capas.
  Se descartó la alternativa de cuatro proyectos por módulo: el doble de proyectos para el mismo resultado.
- **Cómo se cumple:** **un único** test `[Theory]` recorre los módulos de `AcmeModules` y llama al helper
  `ModuleLayering.AssertCleanArchitecture` para cada uno. No hay una clase de test por módulo (ver `06-testing-y-reglas-de-arquitectura.md`).
  **Compromiso aceptado:** el compilador no lo garantiza; lo garantiza el test en CI.

### R-020 — Forma provisional hasta validar un slice de referencia · OBLIGATORIA · Nivel 2
- **Qué:** toda forma arquitectónica nueva sin implementación de referencia es PROVISIONAL. Se construye en **un**
  slice, se valida y solo entonces se marca CONFIRMADA y se replica.
- **Por qué:** replicar una forma equivocada en diez módulos sale caro.
- **Cómo se cumple:** G-08.

### R-021 — `type` de ProblemDetails solo desde `ProblemTypes` · OBLIGATORIA · Nivel 1
- **Qué:** todo ProblemDetails de error toma su `type` de la taxonomía única `ProblemTypes`, también los 401/403/404
  que genera el framework. No se permiten literales en línea. Una costura de error nueva añade su categoría a la
  taxonomía. Solo el tipo `validation` lleva el diccionario `errors`.
- **Por qué:** el cliente discrimina "error de validación" frente a "error de negocio" por `type`, así que las
  costuras no pueden divergir.
- **Cómo se cumple:** revisión y un test que busca literales `type =` fuera de `ProblemTypes` (ver `06`).

### R-022 — Auditoría y borrado lógico en el módulo dueño · OBLIGATORIA · Nivel 1
- **Qué:** si un módulo escribe una tabla con columnas de auditoría o `IsDeleted`, su entidad implementa
  `IAuditable`/`ISoftDeletable` y su contexto registra los interceptores y el filtro `!IsDeleted`.
- **Por qué:** la convención se aplica donde realmente se ejecuta la escritura.
- **Cómo se cumple:** test de convención (ver `03-persistencia-y-unit-of-work.md` y `06`).

---

## 4. Puertas de calidad G-01…G-10

Cada puerta emite un veredicto **PASA / BLOQUEADA / DIFERIDA** con evidencia, confianza (ALTA, MEDIA o BAJA),
cobertura de evidencia (COMPLETA, PARCIAL o DÉBIL) y carga de supuestos.

| Puerta | Propósito | Evidencia requerida | Bloquea si… | Nivel |
|---|---|---|---|---|
| **G-01** Equivalencia | Preservar el comportamiento previo (en migraciones) | Inventario del original, tests de equivalencia y diff de contrato | Falta evidencia o hay divergencia sin explicar | 1 |
| **G-02** Límites y datos | Hacer cumplir R-002/3/4/5/15 | Un escritor por tabla, sin DbContext ni IQueryable filtrados, SQL solo vía ejecutores | Hay una escritura cruzada o una fuga | 2 |
| **G-03** Dispatch e idempotencia | Hacer cumplir R-006/R-013 | Mutaciones vía dispatcher, comandos clasificados Replayable/OnlineOnly | Algo se salta el pipeline o un replayable no lleva `operationId` | 1/3 |
| **G-04** Efectos externos | Hacer cumplir R-011/R-012 | Clasificación síncrono/outbox, adaptadores tipados, local frente a externo | Se marca completado con reconciliación pendiente o hay *fire-and-forget* | 3 |
| **G-05** Observabilidad y release | Hacer cumplir R-009 | Logs, trazas, métricas, `X-Correlation-Id`, smoke tests, health checks y checklist | Falta instrumentación o fallan smoke/health | 1 |
| **G-06** Despliegue | Disciplina de ejecución | Sin auto-migración, configuración validada al arrancar, preparado para contenedor | Hay auto-migración en prod o configuración sin validar | 1 |
| **G-07** Postura de gobernanza | No construir sobre decisiones diferidas | Estado de los ADRs y ámbitos activados | Se activa algo diferido sin decisión registrada | 1 |
| **G-08** Slice de referencia | Hacer cumplir R-020 | Slice validado, forma registrada y replicación autorizada | Se replica antes de validar | 2 |
| **G-09** Drift de migraciones | Proteger el esquema | `dotnet ef migrations has-pending-model-changes` limpio; la migración baseline tiene `Up()`/`Down()` vacíos | Hay cambios de modelo pendientes o un delta destructivo sobre tablas existentes | 1 |
| **G-10** Re-drive protegido | Evitar duplicar efectos al re-ejecutar | Tests que prueban que no se re-ejecuta si pudo existir un efecto durable | El re-drive no tiene esa garantía probada | 3 |

Puertas de release (dentro de G-05). **Duras:** build, todos los tests, check de drift, health en TEST, smoke tests,
checklist aprobado, evidencia de equivalencia y tags estándar visibles en las trazas de TEST. **Blandas**
(admiten excepción documentada): clasificación de efectos externos, inventario de consultas, deuda conocida y notas
de rollback. **Criterios de rollback:** health *Unhealthy* o *Degraded* tras desplegar, un pico de errores en los
primeros 15 minutos o un smoke test fallido.

---

## 5. Taxonomía de módulos

### 5.1 Módulo de flujo frente a módulo de servicio compartido · Nivel 2

| | Módulo de flujo | Módulo de servicio compartido |
|---|---|---|
| Representa | Un flujo de negocio de principio a fin, con estados | Una capacidad reutilizable (datos, operaciones o referencia) |
| Capas | `Api/Application/Domain/Infrastructure` completas | `Application` opcional (solo si tiene handlers despachados) |
| Endpoints | Sí, en su grupo de rutas | Normalmente ninguno (`IncludeInOpenApi => false`) |
| Expuesto a otros módulos | No (nadie depende de un flujo) | Mediante **puertos** declarados en `Acme.Shared.Contracts` |
| Modelo | Agregados ricos si hay invariantes | Anémico si no hay transiciones |
| Ejemplo Acme | `Orders` | `FileStorage`, `Authorization` |

Heurísticas de clasificación:

- ¿Tiene un flujo con estados de inicio y fin identificables? → flujo.
- ¿Es dueño de las transiciones de estado de entidades clave (estado del pedido)? → flujo.
- ¿Coordina varios servicios compartidos para una operación de usuario? → flujo.
- ¿Expone datos u operaciones que consumen varios flujos? → servicio compartido.
- ¿Son sobre todo datos de referencia o de lectura? → servicio compartido, posiblemente anémico.
- ¿Es dueño de escrituras de entidades centrales en nombre de varios flujos? → servicio compartido con puertos de escritura.

Alternativas descartadas: la **taxonomía plana**, porque las capacidades reutilizables se duplican o acaban en
helpers globales (vuelve el *God service*), y la **taxonomía de tres niveles** con módulos de "orquestación",
porque es sobreingeniería.

**Regla anti-cajón de sastre:** toda operación de un servicio compartido debe tener al menos un consumidor en otro
módulo a través de un puerto declarado. Si solo la usa su propio módulo, no va en `Shared.Contracts`.

**Los límites evolucionan:** el mapa de módulos no es eterno. Como el consumidor depende del puerto, mover la
implementación a otro módulo no rompe a nadie.

### 5.2 Puertos de capacidad · Nivel 2

Un **puerto de capacidad** es una interfaz con intención (no CRUD genérico) que un módulo ofrece a otros:

```csharp
// Acme.Shared.Contracts/Ports/FileStorage/IFileStore.cs
using Acme.Shared.Contracts.Results;

namespace Acme.Shared.Contracts.Ports.FileStorage;

/// <summary>Idempotent file store. WriteAsync overwrites unconditionally; a missing file is a failure Result.</summary>
public interface IFileStore
{
    Task<Result> WriteAsync(FileStorageKey key, byte[] content, CancellationToken ct = default);
    Task<Result<byte[]>> ReadAsync(FileStorageKey key, CancellationToken ct = default);
    Task<Result<bool>> ExistsAsync(FileStorageKey key, CancellationToken ct = default);
    Task<Result> DeleteAsync(FileStorageKey key, CancellationToken ct = default);
}

/// <summary>Built only from stable caller-supplied identifiers (no clock component) so replays hit the same key.</summary>
public sealed record FileStorageKey(string Area, string RelativePath, string FileName)
{
    public string FullRelativePath => $"{Area}/{RelativePath}/{FileName}";
}
```

**Dónde vive el puerto:** si lo consume otro módulo, en `Acme.Shared.Contracts/Ports/<Dueño>/`, porque los módulos no
pueden referenciarse entre sí. Si de momento solo lo usa el propio módulo, puede vivir en su
`Application/Capabilities/`, pero se mueve a `Shared.Contracts` en cuanto aparece un segundo consumidor. La
implementación siempre está en el `Infrastructure/` del módulo dueño.

Invariantes del ejemplo `IFileStore`: no lee el reloj, no hace consultas a la BD (el llamante aporta todas las partes
de la clave), ninguna ruta física cruza el puerto y nunca registra en logs el contenido (ni bytes ni base64).

### 5.3 Patrón "módulo de solo lectura expuesto por puertos" · Nivel 2

Sirve para capacidades transversales que leen tablas compartidas, por ejemplo la autorización (usuarios, roles,
permisos):

1. La capacidad vive en su propio módulo (`Acme.Modules.Authorization`) con `Domain/` e `Infrastructure/`,
   sin `Api/` ni `Application/`.
2. **Solo los hosts** (`Acme.Api` y `Acme.WorkerHost`) referencian el proyecto del módulo, para llamar a
   `AddAuthorizationModule()`.
   Todos los demás consumidores, incluido `Acme.Shared.Api`, dependen de los puertos de
   `Acme.Shared.Contracts.Authorization`.
3. Un test (`AuthorizationModuleIsolationTests`) comprueba que ningún otro proyecto (módulos ni `Shared.*`) lo referencia.

```csharp
// Acme.Shared.Contracts/Authorization/IUserPermissionsQuery.cs
namespace Acme.Shared.Contracts.Authorization;

public interface IUserPermissionsQuery
{
    Task<bool> HasAnyPermissionAsync(string userId, IReadOnlySet<string> permissionCodes, CancellationToken ct);
}
```

### 5.4 Contribución de políticas de autorización por módulo · Nivel 2

En lugar de un fichero central de políticas que se edita a mano, cada módulo declara sus políticas como **datos**:

```csharp
// Acme.Shared.Contracts/Authorization/IProvidesAuthorizationPolicies.cs
namespace Acme.Shared.Contracts.Authorization;

public interface IProvidesAuthorizationPolicies
{
    IEnumerable<AuthorizationPolicyDescriptor> GetPolicies();
}

public sealed record AuthorizationPolicyDescriptor(string PolicyName, IReadOnlyList<string> RequiredPermissionCodes);
```

El host agrega todas las contribuciones y las políticas generales en una sola llamada a `AddAuthorization`.
El handler de permisos y la política de respaldo están en `02-dispatcher-y-pipeline.md`.
**Compromiso aceptado:** quien revisa debe mirar la contribución de cada módulo en vez de un único fichero.

### 5.5 Propiedad de tablas

- Se mantiene un documento `docs/data-access/table-ownership-map.md` con una fila por tabla: tabla, módulo dueño,
  `DbContext` de ejecución y notas. **Solo se registra lo que está evidenciado**; lo desconocido queda como hueco,
  nunca se inventa. El mapa crece un slice cada vez.
- Las **tablas de infraestructura compartida** (outbox, registros de idempotencia, intentos externos) son de la capa de
  persistencia compartida, no de un agregado de flujo. La regla de un escritor por tabla se sigue aplicando por tabla:
  el worker es el único que escribe el ciclo de vida del outbox y la API solo inserta mediante el puerto productor
  dentro de su UoW.
- Un contexto de módulo puede **mapear** una tabla compartida solo para enlistar inserciones en su UoW, sin ser su dueño.
- Los `DbContext` de ejecución **no son autoridad de esquema**: solo el `DbContext` agregado de diseño genera
  migraciones (ver `03-persistencia-y-unit-of-work.md`).

### 5.6 Mapa de módulos de ejemplo (Acme)

| Módulo | Tipo | Endpoints | Notas |
|---|---|---|---|
| `Orders` | Flujo (referencia) | `/api/v1/orders/...` | Slice canónico que se copia para nuevos flujos |
| `DocumentArchive` | Flujo con efecto externo | Sí | Comando reintentable que sube documentos al gestor documental externo vía outbox (`IExternalDmsClient`) |
| `FileStorage` | Servicio compartido | No | Puerto `IFileStore`, adaptador de sistema de ficheros |
| `Authorization` | Solo lectura, expuesto por puertos | No | Usuarios, roles y permisos |

---

## 6. Estructura de la solución y de cada módulo

### 6.1 Árbol de la solución

```text
Acme.sln
Directory.Build.props
Directory.Packages.props
global.json
src/
  Acme.Api/                                  # raíz de composición (WebApplication)
    Configuration/StartupConfigurationValidator.cs
    Program.cs
    appsettings.json, appsettings.Development.json, appsettings.Test.json, appsettings.Production.json
  Acme.WorkerHost/                           # worker del outbox (solo endpoints de health)       [Nivel 3]
    Configuration/  Health/  Observability/  Program.cs
  Acme.AppHost/                              # .NET Aspire (solo desarrollo local)
  Modules/
    Orders/Acme.Modules.Orders.csproj
    DocumentArchive/Acme.Modules.DocumentArchive.csproj
    FileStorage/Acme.Modules.FileStorage.csproj
    Authorization/Acme.Modules.Authorization.csproj
  Persistence/
    Acme.Persistence.Migrations/             # DbContext agregado de diseño + migraciones
  Shared/
    Acme.ServiceDefaults/                    # pipeline OTel base, health por defecto, resiliencia HTTP
    Acme.Shared.Contracts/                   # puertos y contratos entre módulos. SIN HTTP, SIN paquetes
      Authorization/  Observability/  Persistence/  Ports/  Results/  Traceability/
    Acme.Shared.Application/                 # mediador propio: Dispatch/, Validation/, DependencyInjection/
    Acme.Shared.Application.Behaviors/       # pipeline behaviors + Use*Behavior()
    Acme.Shared.Api/                         # TODO lo HTTP
      Auth/  Correlation/  Exceptions/  Health/  Observability/  Results/  Traceability/
      IModule.cs  SharedApiExtensions.cs  OpenApiModuleExtensions.cs
    Acme.Shared.Persistence/                 # puertos: IReadRepository<T>, IRepository<T>, IUnitOfWork, ISql*Executor
    Acme.Shared.Persistence.EntityFramework/ # implementaciones EF (repos, UoW, auditoría, outbox, idempotencia)
    Acme.Shared.Persistence.Dapper/          # ISql*Executor con Dapper (solo lo conecta el host)
    Acme.Shared.Idempotency/                 # contratos de idempotencia                                [Nivel 3]
    Acme.Shared.Outbox/                      # núcleo del outbox independiente del host                 [Nivel 3]
tests/
  Acme.ArchitectureTests/
  Acme.Modules.Orders.Tests/
  Acme.Shared.Api.Tests/
  Acme.Shared.Application.Tests/
  Acme.WorkerHost.Tests/
  Acme.SmokeTests/
docs/
  adr/  decision-log/  data-access/table-ownership-map.md
```

### 6.2 Estructura de un módulo de flujo (plantilla canónica)

```text
src/Modules/Orders/
  Acme.Modules.Orders.csproj
  Api/
    OrdersModule.cs                          # IModule (+ IProvidesAuthorizationPolicies) y grupo de rutas
    Requests/PlaceOrderRequest.cs            # records de petición HTTP (solo payload)
  Application/
    Commands/PlaceOrder/
      PlaceOrderCommand.cs                   # record : ICommand<Result<Guid>>
      PlaceOrderHandler.cs                   # ICommandHandler<PlaceOrderCommand, Result<Guid>>
      PlaceOrderValidator.cs                 # IValidator<PlaceOrderCommand>
    Queries/GetOrderById/
      GetOrderByIdQuery.cs                   # record : IQuery<Result<OrderDto>>
      GetOrderByIdHandler.cs
      OrderByIdSpec.cs                       # Ardalis Specification<Order>
      OrderDto.cs
  Domain/
    Order.cs  OrderLine.cs  OrderStatus.cs   # agregado: setters privados y constructor privado para EF
  Infrastructure/
    OrdersInfrastructureExtensions.cs        # AddOrdersInfrastructure(): DbContext + repositorios
    Persistence/
      OrdersDbContext.cs                     # contexto de EJECUCIÓN, esquema "orders", solo sus tablas
      OrdersReadRepository.cs                # RepositoryBase<T> : IReadRepository<T>
      Configurations/OrderConfiguration.cs
```

Reglas de la plantilla:

- **Namespace = carpeta.** `Acme.Modules.Orders.Application.Commands.PlaceOrder`. Los tests de capas trabajan por
  prefijo de namespace y la telemetría deriva de él el nombre del módulo.
- Un módulo que todavía es un esqueleto mantiene cada capa con una clase marcador vacía (`OrdersDomainMarker`).
- Dirección intramódulo: `Api → Infrastructure → Application → Domain` (el `Api` puede llamar a la extensión
  `Add<Module>Infrastructure()`).

### 6.3 Estructura de un módulo de servicio compartido

```text
src/Modules/FileStorage/
  Acme.Modules.FileStorage.csproj
  Api/FileStorageModule.cs                   # IModule, IncludeInOpenApi = false, MapEndpoints vacío
  Domain/FileStorageDomainMarker.cs
  Infrastructure/
    LocalFileSystemFileStore.cs              # implementa Acme.Shared.Contracts.Ports.FileStorage.IFileStore
    FileStorageOptions.cs                    # SectionName = "FileStorage"; StorageRoot validado al arrancar
    FileStorageInfrastructureExtensions.cs
```

---

## 7. Grafo de referencias permitido y prohibido

### 7.1 Referencias de proyecto (lo que va en cada `.csproj`)

```text
Acme.Shared.Contracts                    (sin referencias, sin paquetes)   ← raíz de todo
Acme.Shared.Outbox                       → Contracts
Acme.Shared.Idempotency                  → Contracts
Acme.Shared.Persistence                  → Contracts                         [Ardalis.Specification]
Acme.Shared.Application                  → Contracts, Outbox
Acme.Shared.Application.Behaviors        → Application, Persistence, Idempotency
Acme.Shared.Persistence.EntityFramework  → Persistence, Idempotency, Outbox  [EF Core SqlServer, Ardalis.Specification.EntityFrameworkCore]
Acme.Shared.Persistence.Dapper           → Persistence                       [Dapper]
Acme.Shared.Api                          → Contracts, Application.Behaviors  [Asp.Versioning, OpenApi, Scalar, auth OIDC, OTel, exportadores]
Acme.ServiceDefaults                     (sin referencias de proyecto)       [OTel instrumentación + OTLP, resiliencia, service discovery]

Módulo de flujo (Orders)                 → Shared.Api, Shared.Application, Shared.Contracts,
                                           Shared.Persistence (+ .EntityFramework si tiene DbContext propio)
Módulo con outbox (DocumentArchive)      → lo anterior + Shared.Outbox (solo el puerto productor)
Servicio compartido (FileStorage)        → Shared.Api, Shared.Contracts
Solo lectura por puertos (Authorization) → Shared.Contracts                  [EF Core SqlServer]

Acme.Persistence.Migrations              → Shared.Persistence.EntityFramework y los módulos cuyas configuraciones agrega
Acme.Api                                 → ServiceDefaults, Shared.Api, Shared.Application(.Behaviors), Shared.Outbox,
                                           Shared.Persistence.Dapper, Shared.Persistence.EntityFramework, TODOS los módulos
Acme.WorkerHost                          → ServiceDefaults, Shared.Api (solo observabilidad), Shared.Outbox,
                                           Shared.Persistence.EntityFramework, módulos cuyos handlers de outbox aloja
Acme.AppHost                             → Acme.Api, Acme.WorkerHost
```

### 7.2 Diagrama

```text
                    Acme.AppHost (Aspire, local)
                     /                      \
              Acme.Api                   Acme.WorkerHost
     (referencia todos los módulos     (aloja handlers de outbox)
      SOLO para cablear DI)                    |
             |                                 v
             v                           Shared.Outbox ──► Shared.Contracts
      Modules/*  ──(solo puertos)──►  Shared.Contracts ◄── Shared.Persistence
         |   \                              ▲
         |    └──► Shared.Api ──► Shared.Application.Behaviors ──► Shared.Application
         └──► Shared.Persistence(.EntityFramework)
```

### 7.3 Prohibido (y qué test lo vigila)

| Prohibido | Por qué | Test |
|---|---|---|
| Módulo → otro proyecto de módulo | El acoplamiento solo va por puertos | Test de aislamiento sobre referencias de ensamblado |
| Cualquier proyecto salvo los hosts (`Acme.Api`, `Acme.WorkerHost`) → `Acme.Modules.Authorization` | Patrón de solo lectura por puertos | `AuthorizationModuleIsolationTests` |
| Módulo → Dapper / `Shared.Persistence.Dapper` | R-005 | `ModuleDapperIndependenceTests` |
| Módulo → `Sentry*`, `Azure.Monitor*`, `OpenTelemetry.Exporter*` | R-005 (telemetría intercambiable) | `ModuleExporterIndependenceTests` |
| Tipo de módulo → `IOutboxStore` (consumidor) | R-012: solo productor | `OutboxProducerOnlyTests` |
| `Shared.Outbox` → hosting/ASP.NET/`IHostedService` | Núcleo re-hospedable | `OutboxSeamIntegrityTests` |
| `Shared.Api` → cualquier módulo | La capa compartida no conoce el negocio | Test de referencias |
| `Shared.Contracts` → tipos HTTP (`IResult`, `ProblemDetails`, códigos de estado) | Los contratos no dependen del transporte | Test de referencias / paquetes |
| `Domain` → `Application`/`Infrastructure`/`Api` | Clean Architecture | `ModuleLayering` |
| `Application` → `Infrastructure`/`Api`/EF Core | R-003/R-004 | `ModuleLayering` |
| `Infrastructure` → `Api` | Clean Architecture | `ModuleLayering` |
| Dependencias circulares entre módulos | — | Implícito (no hay referencias entre módulos) |

El código de los tests está en `06-testing-y-reglas-de-arquitectura.md`.

---

## 8. Convenciones de nombres

| Elemento | Convención | Ejemplo |
|---|---|---|
| Proyectos | `Acme.<Host>`, `Acme.Shared.<Concern>`, `Acme.Modules.<Module>` | `Acme.Modules.Orders` |
| Tests | `Acme.<Proyecto>.Tests`, `Acme.ArchitectureTests`, `Acme.SmokeTests` | `Acme.Modules.Orders.Tests` |
| Namespaces | `Acme.Modules.<Module>.<Layer>[.<Commands/Queries>.<Slice>]` | `Acme.Modules.Orders.Application.Queries.GetOrderById` |
| Clase de módulo | `<Module>Module : IModule` en `Api/` | `OrdersModule` |
| Registro de infraestructura | `<Module>InfrastructureExtensions.Add<Module>Infrastructure()` | `AddOrdersInfrastructure()` |
| DbContext | `<Module>DbContext`, esquema SQL propio en snake_case | `OrdersDbContext`, esquema `orders` |
| Comando / consulta | `<Verbo><Nombre>Command`, `Get<Nombre>[By<Criterio>]Query` | `PlaceOrderCommand`, `GetOrderByIdQuery` |
| Handler / validador | Mismo nombre + `Handler` / `Validator` | `PlaceOrderHandler` |
| Read models | `<Nombre>Dto` (sealed record) | `OrderDto` |
| Specifications | `<Nombre>By<Criterio>Spec` | `OrderByIdSpec` |
| Petición HTTP | `<Verbo><Nombre>Request` en `Api/Requests/` | `PlaceOrderRequest` |
| Códigos de error | `snake_case` con puntos, `modulo.motivo` | `orders.not_found`, `orders.lines_required` |
| Rutas | `/api/v{version:apiVersion}/<modulo-kebab>/<recurso-kebab>` | `/api/v1/orders/{orderId:guid}` |
| Nombres de endpoint | `WithName("<Verbo><Recurso>")`, únicos (clientes tipados) | `GetOrderById` |
| Tags de telemetría | `acme.<snake_case>` | `acme.correlation_id` |
| Métricas | `acme.<area>.<medida>` | `acme.dispatch.duration` |
| Secciones de configuración | PascalCase; las clases de opciones exponen `const string SectionName` | `Observability`, `OutboxWorker` |
| Secretos en configuración | Solo *referencias* (`...SecretRef` = nombre de la variable de entorno) | `SentryDsnSecretRef: "ACME_SENTRY_DSN"` |
| Comentarios | Citan la regla o el ADR que implementan | `// R-010: no migrations at startup.` |

---

## 9. Directory.Build.props y gestión central de paquetes

**Nivel 1.** Los valores por defecto son estrictos desde el primer día:

```xml
<!-- Directory.Build.props -->
<Project>
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <LangVersion>latest</LangVersion>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
    <GenerateDocumentationFile>false</GenerateDocumentationFile>
    <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>
    <NuGetAudit>true</NuGetAudit>
    <NuGetAuditMode>all</NuGetAuditMode>
  </PropertyGroup>
</Project>
```

```xml
<!-- Directory.Packages.props — use the latest stable of each line; every non-obvious pin carries a WHY comment -->
<Project>
  <PropertyGroup>
    <CentralPackageTransitivePinningEnabled>true</CentralPackageTransitivePinningEnabled>
  </PropertyGroup>
  <ItemGroup>
    <!-- DI / hosting abstractions -->
    <PackageVersion Include="Microsoft.Extensions.DependencyInjection" Version="10.0.0" />
    <PackageVersion Include="Microsoft.Extensions.DependencyInjection.Abstractions" Version="10.0.0" />
    <PackageVersion Include="Microsoft.Extensions.Hosting.Abstractions" Version="10.0.0" />
    <PackageVersion Include="Microsoft.Extensions.Options.ConfigurationExtensions" Version="10.0.0" />
    <!-- Data -->
    <PackageVersion Include="Microsoft.EntityFrameworkCore" Version="10.0.0" />
    <PackageVersion Include="Microsoft.EntityFrameworkCore.Relational" Version="10.0.0" />
    <PackageVersion Include="Microsoft.EntityFrameworkCore.SqlServer" Version="10.0.0" />
    <PackageVersion Include="Microsoft.EntityFrameworkCore.Design" Version="10.0.0" />
    <PackageVersion Include="Ardalis.Specification" Version="9.3.1" />
    <PackageVersion Include="Ardalis.Specification.EntityFrameworkCore" Version="9.3.1" />
    <PackageVersion Include="Dapper" Version="2.1.66" />
    <PackageVersion Include="Microsoft.Data.SqlClient" Version="6.1.1" />
    <!-- HTTP / API -->
    <PackageVersion Include="Asp.Versioning.Http" Version="10.0.0" />
    <!-- Bridges {version:apiVersion} into the native OpenAPI generator; without it versioned endpoints are missing
         from the documents. Use the stable release when available. -->
    <PackageVersion Include="Asp.Versioning.OpenApi" Version="10.0.0-rc.1" />
    <PackageVersion Include="Microsoft.AspNetCore.OpenApi" Version="10.0.0" />
    <PackageVersion Include="Scalar.AspNetCore" Version="2.5.0" />
    <!-- OIDC JWT bearer validation (pick the package matching your provider) -->
    <PackageVersion Include="Microsoft.AspNetCore.Authentication.JwtBearer" Version="10.0.0" />
    <!-- Aspire service defaults + OpenTelemetry -->
    <PackageVersion Include="Microsoft.Extensions.ServiceDiscovery" Version="10.0.0" />
    <PackageVersion Include="Microsoft.Extensions.Http.Resilience" Version="10.0.0" />
    <PackageVersion Include="OpenTelemetry.Extensions.Hosting" Version="1.15.0" />
    <PackageVersion Include="OpenTelemetry.Instrumentation.AspNetCore" Version="1.15.0" />
    <PackageVersion Include="OpenTelemetry.Instrumentation.Http" Version="1.15.0" />
    <PackageVersion Include="OpenTelemetry.Instrumentation.Runtime" Version="1.15.0" />
    <PackageVersion Include="OpenTelemetry.Exporter.OpenTelemetryProtocol" Version="1.15.0" />
    <!-- Optional sinks: exporter-only package (NOT the *.AspNetCore distro, which re-adds instrumentation) -->
    <PackageVersion Include="Azure.Monitor.OpenTelemetry.Exporter" Version="1.4.0" />
    <PackageVersion Include="Sentry" Version="6.0.0" />
    <PackageVersion Include="Sentry.OpenTelemetry" Version="6.0.0" />
    <!-- Tests -->
    <PackageVersion Include="Microsoft.NET.Test.Sdk" Version="18.0.0" />
    <PackageVersion Include="xunit" Version="2.9.3" />
    <PackageVersion Include="xunit.runner.visualstudio" Version="3.1.5" />
    <PackageVersion Include="Xunit.SkippableFact" Version="1.5.23" />
    <PackageVersion Include="AwesomeAssertions" Version="9.0.0" />
    <PackageVersion Include="Microsoft.AspNetCore.Mvc.Testing" Version="10.0.0" />
    <PackageVersion Include="Microsoft.AspNetCore.TestHost" Version="10.0.0" />
    <PackageVersion Include="Microsoft.EntityFrameworkCore.Sqlite" Version="10.0.0" />
  </ItemGroup>
</Project>
```

Notas:

- **Sin MediatR, FluentValidation, Ardalis.Result ni Serilog.** El mediador, el validador y `Result` son propios (ver
  `02`), y el logging es `ILogger` con OpenTelemetry. Así se evitan dependencias con licencia o política inciertas y
  los slices solo dependen de puertos propios.
- `AwesomeAssertions` sustituye a FluentAssertions por cuestiones de licencia.
- Con `TreatWarningsAsErrors` y NuGet Audit, un paquete **transitivo** vulnerable rompe el build. La solución es fijarlo
  explícitamente en `Directory.Packages.props` (con *transitive pinning*) y anotar el motivo en un comentario.
- Si la plantilla del AppHost de Aspire no admite CPM, pon `<ManagePackageVersionsCentrally>false</ManagePackageVersionsCentrally>`
  en su `.csproj`.

---

## 10. Contrato API

**Nivel 1.** Decisiones:

1. **Solo Minimal APIs**, sin controladores MVC. Descartados: los controladores MVC (descubrimiento global, así que un
  módulo no encapsula sus rutas), la mezcla MVC + Minimal (dos sistemas de rutas) y los mini-hosts por módulo
  (rompen el despliegue único).
2. **Cada módulo es dueño de su grupo de rutas.** El host no define rutas de negocio.
3. **Registro solo desde la raíz de composición.** Ningún módulo se auto-registra ni registra a otro.
4. **Versionado** con `Asp.Versioning.Http` por **segmento de URL** (`/api/v1/...`): versión por defecto 1.0, se asume
  si no se especifica y las versiones se informan en la respuesta. Se configura una sola vez en `Shared.Api`.
5. **Aislamiento HTTP:** `Shared.Contracts` no contiene tipos HTTP, y ni `Domain` ni `Application` referencian `Microsoft.AspNetCore.*`.
6. **Un único mapeo `Result → HTTP`**, `ToHttpResult()`, definido en `Shared.Api`.
7. **El contexto de la petición** (correlación, idioma, dispositivo) se extrae en middleware, nunca en los handlers
  (ver `02`).
8. **Cada endpoint declara su política de autorización** de forma explícita, en el endpoint o en el grupo. Los
  endpoints anónimos (`/health*`, OpenAPI, Scalar) usan `.AllowAnonymous()`.
9. **Rutas nuevas y limpias.** En una migración no se arrastran las rutas antiguas. Los *wrappers* de compatibilidad
  solo se admiten como excepción, con fecha de retirada y registrados como deuda. Cambiar el nombre de una ruta no da
  permiso para cambiar en silencio la semántica: cualquier cambio de forma, código o cabecera se documenta.
10. `Program.cs` contiene solo registro de servicios, middleware, módulos y hosting.

No son objetivos: gRPC ni GraphQL.

### 10.1 La costura `IModule`

```csharp
// Acme.Shared.Api/IModule.cs
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;

namespace Acme.Shared.Api;

/// <summary>Module self-registration seam. The thin host only composes modules (R-007).</summary>
public interface IModule
{
    /// <summary>Stable module name: telemetry tags, route grouping, OpenAPI document key.</summary>
    string Name { get; }

    string OpenApiGroupName => Name;

    /// <summary>Shared-service modules with no endpoints return false.</summary>
    bool IncludeInOpenApi => true;

    IServiceCollection RegisterServices(IServiceCollection services);

    void MapEndpoints(IEndpointRouteBuilder endpoints);
}
```

```csharp
// Acme.Shared.Api/OpenApiModuleExtensions.cs
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Routing;

namespace Acme.Shared.Api;

public static class OpenApiModuleExtensions
{
    /// <summary>Assigns the route group to the module's OpenAPI document (no-op when excluded).</summary>
    public static RouteGroupBuilder WithModuleOpenApi(this RouteGroupBuilder group, IModule module)
    {
        if (module.IncludeInOpenApi)
        {
            group.WithGroupName(module.OpenApiGroupName);
        }

        return group;
    }
}
```

### 10.2 Endpoints de un módulo de flujo: "extraer, despachar, mapear"

```csharp
// Acme.Modules.Orders/Api/OrdersModule.cs
using Acme.Modules.Orders.Api.Requests;
using Acme.Modules.Orders.Application.Commands.PlaceOrder;
using Acme.Modules.Orders.Application.Queries.GetOrderById;
using Acme.Modules.Orders.Infrastructure;
using Acme.Shared.Api;
using Acme.Shared.Api.Results;
using Acme.Shared.Application.Dispatch;
using Acme.Shared.Contracts.Authorization;
using Asp.Versioning;
using Asp.Versioning.Builder;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;

namespace Acme.Modules.Orders.Api;

public sealed class OrdersModule : IModule, IProvidesAuthorizationPolicies
{
    public const string OrdersReadPolicy = "ORDERS_READ";
    public const string OrdersWritePolicy = "ORDERS_WRITE";

    public string Name => "Orders";

    public IServiceCollection RegisterServices(IServiceCollection services) =>
        services.AddOrdersInfrastructure();

    public IEnumerable<AuthorizationPolicyDescriptor> GetPolicies() =>
    [
        new(OrdersReadPolicy, ["orders.read"]),
        new(OrdersWritePolicy, ["orders.write"]),
    ];

    public void MapEndpoints(IEndpointRouteBuilder endpoints)
    {
        ApiVersionSet versionSet = endpoints
            .NewApiVersionSet(Name)
            .HasApiVersion(new ApiVersion(1, 0))
            .Build();

        var group = endpoints
            .MapGroup("/api/v{version:apiVersion}/orders")
            .WithApiVersionSet(versionSet)
            .WithTags(Name)
            .WithModuleOpenApi(this);

        group.MapGet("/{orderId:guid}", async (Guid orderId, ISender sender, CancellationToken ct) =>
            {
                var result = await sender.SendAsync(new GetOrderByIdQuery(orderId), ct).ConfigureAwait(false);
                return result.ToHttpResult();
            })
            .MapToApiVersion(new ApiVersion(1, 0))
            .WithName("GetOrderById")
            .ProducesResult<OrderDto>()
            .RequireAuthorization(OrdersReadPolicy);

        group.MapPost("/", async (PlaceOrderRequest request, ISender sender, CancellationToken ct) =>
            {
                var command = new PlaceOrderCommand(
                    request.CustomerId,
                    request.ShippingAddress,
                    request.Lines?.Select(l => new PlaceOrderLine(l.Sku, l.Quantity, l.UnitPrice)).ToList() ?? []);

                var result = await sender.SendAsync(command, ct).ConfigureAwait(false);
                return result.ToHttpResult();
            })
            .MapToApiVersion(new ApiVersion(1, 0))
            .WithName("PlaceOrder")
            .ProducesResult<Guid>()
            .RequireAuthorization(OrdersWritePolicy);
    }
}
```

`PlaceOrderCommand(string CustomerId, string ShippingAddress, IReadOnlyList<PlaceOrderLine> Lines) : ICommand<Result<Guid>>`, `PlaceOrderLine(Sku, Quantity, UnitPrice)`, `GetOrderByIdQuery` y sus handlers están completos en `05-modulo-de-ejemplo-y-composicion.md`. Los endpoints inyectan `ISender`, la cara mínima del mediador (ver `02`).

Módulo de servicio compartido sin superficie HTTP:

```csharp
// Acme.Modules.FileStorage/Api/FileStorageModule.cs
using Acme.Modules.FileStorage.Infrastructure;
using Acme.Shared.Api;
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;

namespace Acme.Modules.FileStorage.Api;

public sealed class FileStorageModule : IModule
{
    public string Name => "FileStorage";

    public bool IncludeInOpenApi => false;

    public IServiceCollection RegisterServices(IServiceCollection services) =>
        services.AddFileStorageInfrastructure();

    public void MapEndpoints(IEndpointRouteBuilder endpoints)
    {
        // Capability port only (IFileStore); no HTTP endpoints.
    }
}
```

### 10.3 Reglas para DTOs

- **Peticiones HTTP:** `sealed record` en `Api/Requests/`, **solo payload**. No llevan `operationId`, correlación,
  usuario, idioma ni dispositivo: eso llega por cabeceras, middleware y claims.
- El endpoint traduce la petición a un **comando o consulta de Application**, que es un tipo distinto, para que el
  contrato HTTP pueda evolucionar sin tocar Application.
- Las **consultas devuelven read models** (`...Dto`, `sealed record`) ya materializados; nunca entidades ni `IQueryable`.
- Los DTOs compartidos entre módulos van en `Shared.Contracts`, y solo si de verdad cruzan un límite.
- Éxito: un `Result<T>` produce **200** con `T` en el cuerpo y un `Result` sin valor produce **204**. Si necesitas
  201 Created, crea un helper específico (`ToCreatedResult`) en `Shared.Api`, nunca en el endpoint.

```csharp
// Acme.Modules.Orders/Api/Requests/PlaceOrderRequest.cs
namespace Acme.Modules.Orders.Api.Requests;

public sealed record PlaceOrderRequest(
    string CustomerId,
    string ShippingAddress,
    IReadOnlyList<PlaceOrderLineRequest>? Lines);

public sealed record PlaceOrderLineRequest(string Sku, int Quantity, decimal UnitPrice);
```

### 10.4 Versionado y OpenAPI por módulo

Política de OpenAPI:

- Un documento por cada módulo incluido más un documento fijo `operational` para health.
- Scalar muestra cada documento como una sección propia, sin un documento agregado.
- Todo depende de `OpenApi:Enabled` (por defecto `true`), de modo que producción lo puede apagar por configuración
  sin redesplegar.
- Se declara un esquema Bearer a nivel de documento.

```csharp
// Acme.Shared.Api/SharedApiExtensions.cs  (versioning + OpenAPI parts)
using Asp.Versioning;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.OpenApi;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.OpenApi;
using Scalar.AspNetCore;

namespace Acme.Shared.Api;

public static partial class SharedApiExtensions
{
    public const string OperationalDocument = "operational";

    public static IServiceCollection AddAcmeApiVersioning(this IServiceCollection services)
    {
        services
            .AddApiVersioning(options =>
            {
                options.DefaultApiVersion = new ApiVersion(1, 0);
                options.AssumeDefaultVersionWhenUnspecified = true;
                options.ReportApiVersions = true;
                options.ApiVersionReader = new UrlSegmentApiVersionReader();
            })
            // REQUIRED: bridges {version:apiVersion} into the native OpenAPI generator.
            .AddOpenApi();

        return services;
    }

    public static IServiceCollection AddAcmeOpenApi(
        this IServiceCollection services, IReadOnlyList<IModule> modules, IConfiguration configuration)
    {
        if (!configuration.GetValue("OpenApi:Enabled", defaultValue: true))
        {
            return services;
        }

        foreach (var module in modules.Where(m => m.IncludeInOpenApi))
        {
            services.AddOpenApi(module.OpenApiGroupName, options => options.AddBearerSecurityScheme());
        }

        services.AddOpenApi(OperationalDocument, options => options.AddBearerSecurityScheme());
        return services;
    }

    public static WebApplication UseAcmeOpenApi(
        this WebApplication app, IReadOnlyList<IModule> modules, IConfiguration configuration)
    {
        if (!configuration.GetValue("OpenApi:Enabled", defaultValue: true))
        {
            return app;
        }

        app.MapOpenApi().AllowAnonymous();

        var documentNames = modules
            .Where(m => m.IncludeInOpenApi)
            .Select(m => m.OpenApiGroupName)
            .Append(OperationalDocument)
            .ToArray();

        app.MapScalarApiReference(options => options
                .WithTitle("Acme API")
                .AddDocuments(documentNames))
            .AllowAnonymous();

        return app;
    }

    private static void AddBearerSecurityScheme(this OpenApiOptions options) =>
        options.AddDocumentTransformer((document, _, _) =>
        {
            document.Components ??= new OpenApiComponents();
            document.Components.SecuritySchemes ??= new Dictionary<string, IOpenApiSecurityScheme>();
            document.Components.SecuritySchemes["Bearer"] = new OpenApiSecurityScheme
            {
                Type = SecuritySchemeType.Http,
                Scheme = "bearer",
                BearerFormat = "JWT",
                In = ParameterLocation.Header,
            };

            document.Security ??= [];
            document.Security.Add(new OpenApiSecurityRequirement
            {
                [new OpenApiSecuritySchemeReference("Bearer", document)] = [],
            });

            return Task.CompletedTask;
        });
}
```

Documentar respuestas con una única fuente de verdad que refleje el mapeo real:

```csharp
// Acme.Shared.Api/Results/EndpointResponseExtensions.cs
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

namespace Acme.Shared.Api.Results;

public static class EndpointResponseExtensions
{
    /// <summary>Exactly the problem statuses ResultHttpExtensions can produce (asserted by a consistency test).</summary>
    public static readonly IReadOnlyList<int> StandardProblemStatusCodes =
    [
        StatusCodes.Status400BadRequest,
        StatusCodes.Status401Unauthorized,
        StatusCodes.Status403Forbidden,
        StatusCodes.Status404NotFound,
        StatusCodes.Status409Conflict,
        StatusCodes.Status500InternalServerError,
    ];

    public static RouteHandlerBuilder ProducesResult<TValue>(this RouteHandlerBuilder builder) =>
        builder.Produces<TValue>(StatusCodes.Status200OK).ProducesStandardProblems();

    public static RouteHandlerBuilder ProducesResult(this RouteHandlerBuilder builder) =>
        builder.Produces(StatusCodes.Status204NoContent).ProducesStandardProblems();

    public static RouteHandlerBuilder ProducesNotImplemented(this RouteHandlerBuilder builder) =>
        builder.ProducesProblem(StatusCodes.Status501NotImplemented);

    public static RouteHandlerBuilder ProducesStandardProblems(this RouteHandlerBuilder builder)
    {
        foreach (var statusCode in StandardProblemStatusCodes)
        {
            builder.ProducesProblem(statusCode);
        }

        return builder;
    }
}
```

---

## 11. Errores: Result → ProblemDetails

**Nivel 1.** Contrato de error:

1. **ProblemDetails RFC 9457** (sustituye a la 7807) para **todos** los errores, generados **solo** en `Acme.Shared.Api`.
2. Cada respuesta de error lleva **`correlationId`** (igual que la cabecera `X-Correlation-Id`) y **`traceId`**, además de `instance`.
3. **Validación (400):** `errors` es un `Dictionary<string, string[]>` con clave por miembro o campo y el `type`
   de validación. Los fallos sin miembro asociado van bajo la clave `"$"`.
4. **Fallos de negocio:** el `type` depende de la categoría, `title = error.Code` y `detail = error.Message`.
5. **401, 403 y 404 del framework** (autenticación, autorización o rutas inexistentes) también reciben su `type` de
   la taxonomía, porque un único `CustomizeProblemDetails` normaliza cualquier `type` ajeno.
6. **500 no controlado:** `type` `internal`, título genérico y sin detalles de la excepción.
7. Regla del cliente: solo el `type` `validation` trae `errors`. Cualquier otro 4xx es un error de negocio.

Alternativas descartadas: un sobre propio no estándar (más trabajo de parseo para el cliente) y cuerpos crudos por
código de estado (inconsistentes).

**Dos canales de fallo intencionados:**

- **La validación se lanza.** `ValidationPipelineBehavior` ejecuta todos los `IValidator<T>`, **agrega todos los
  errores** y lanza `ValidationFailedException : IExpectedFailure` antes del handler (ver `02`). Se mapea a 400.
- **El negocio se devuelve** como `Result` fallido y se mapea con `ToHttpResult()`.

Regla para autores de slices: rechazos de forma o precondición → validador; resultados de dominio → `Result`.

### 11.1 `Result` y `Error` (contrato, en `Acme.Shared.Contracts/Results`)

La **definición canónica** de `Result`, `Result<TValue>`, `IValueResult`, `Error` y `ErrorType` está en
`02-dispatcher-y-pipeline.md` §6. No se duplica aquí, para que no haya dos versiones. Lo que el mapeo HTTP necesita saber:

- `Result.IsSuccess` / `IsFailure` / `Error`, y `Result<TValue>.Value`, que lanza una excepción si el resultado es fallido.
- `IValueResult` permite leer el valor sin conocer `TValue`. Lo usan behaviors y tests.
- Hay conversiones implícitas desde `TValue` (éxito) y desde `Error` (fallo), así que un handler puede devolver
  `return order.ToDto();` o `return Error.NotFound(...);` directamente.
- `Error(Code, Message, Type, Member?)`. `Member` solo lo usa el canal de validación.
- `ErrorType`: `None`, `Validation`, `NotFound`, `Conflict`, `Failure`, `NotImplemented`, `Forbidden`.

`Forbidden` existe para reglas de negocio del tipo "este usuario no puede cancelar un pedido ajeno". La autorización
por política la resuelve el middleware y responde 403 directamente. Si la autorización se aplica en el dispatch, se
lanza `PermissionDeniedException`, que también acaba en 403 (§11.4).

### 11.2 Taxonomía `ProblemTypes` (R-021)

```csharp
// Acme.Shared.Api/Results/ProblemTypes.cs
using Acme.Shared.Contracts.Results;
using Microsoft.AspNetCore.Http;

namespace Acme.Shared.Api.Results;

/// <summary>The single source of RFC 9457 "type" URIs. Never write a type literal anywhere else (R-021).</summary>
public static class ProblemTypes
{
    /// <summary>Stable, documented base. Replace with a URL your organization controls.</summary>
    public const string Base = "https://errors.acme.example/";

    public const string Validation = Base + "validation";
    public const string BadRequest = Base + "bad-request";
    public const string Unauthorized = Base + "unauthorized";
    public const string Forbidden = Base + "forbidden";
    public const string NotFound = Base + "not-found";
    public const string Conflict = Base + "conflict";
    public const string InvalidState = Base + "invalid-state";
    public const string Internal = Base + "internal";
    public const string NotImplemented = Base + "not-implemented";
    public const string ServiceUnavailable = Base + "service-unavailable";

    public static string ForError(ErrorType type) => type switch
    {
        ErrorType.Validation => Validation,
        ErrorType.NotFound => NotFound,
        ErrorType.Conflict => Conflict,
        ErrorType.Forbidden => Forbidden,
        ErrorType.NotImplemented => NotImplemented,
        _ => Internal,
    };

    public static int StatusFor(ErrorType type) => type switch
    {
        ErrorType.Validation => StatusCodes.Status400BadRequest,
        ErrorType.NotFound => StatusCodes.Status404NotFound,
        ErrorType.Conflict => StatusCodes.Status409Conflict,
        ErrorType.Forbidden => StatusCodes.Status403Forbidden,
        ErrorType.NotImplemented => StatusCodes.Status501NotImplemented,
        _ => StatusCodes.Status500InternalServerError,
    };

    /// <summary>Type for problems produced by the framework itself (status code pages, auth challenges).</summary>
    public static string ForStatus(int statusCode) => statusCode switch
    {
        StatusCodes.Status400BadRequest => BadRequest,
        StatusCodes.Status401Unauthorized => Unauthorized,
        StatusCodes.Status403Forbidden => Forbidden,
        StatusCodes.Status404NotFound => NotFound,
        StatusCodes.Status409Conflict => Conflict,
        StatusCodes.Status422UnprocessableEntity => InvalidState,
        StatusCodes.Status501NotImplemented => NotImplemented,
        StatusCodes.Status503ServiceUnavailable => ServiceUnavailable,
        _ => Internal,
    };
}
```

Para comandos reintentables (Nivel 3) existe además `ForReplayRejection(OperationStatus)`, que mapea a
`conflict`/`invalid-state`/`forbidden`, y una sobrecarga `ToHttpResult(this Result<OperationSyncResult>)`. Ambos se
describen en `04-outbox-e-idempotencia.md`.

### 11.3 Mapeador `Result → IResult`

```csharp
// Acme.Shared.Api/Results/ResultHttpExtensions.cs
using Acme.Shared.Contracts.Results;
using Microsoft.AspNetCore.Http;

namespace Acme.Shared.Api.Results;

/// <summary>The ONLY Result→HTTP mapping. correlationId/traceId are added centrally by CustomizeProblemDetails.</summary>
public static class ResultHttpExtensions
{
    public static IResult ToHttpResult(this Result result) =>
        result.IsSuccess ? TypedResults.NoContent() : ToProblem(result.Error);

    public static IResult ToHttpResult<TValue>(this Result<TValue> result) =>
        result.IsSuccess ? TypedResults.Ok(result.Value) : ToProblem(result.Error);

    public static IResult ToProblem(Error error)
    {
        if (error.Type == ErrorType.Validation)
        {
            // A Result-based validation failure uses the same shape as the thrown validation channel.
            var key = string.IsNullOrEmpty(error.Member) ? "$" : error.Member;
            return TypedResults.ValidationProblem(
                errors: new Dictionary<string, string[]> { [key] = [error.Message] },
                title: "Validation failed",
                type: ProblemTypes.Validation);
        }

        return TypedResults.Problem(
            title: error.Code,
            detail: error.Message,
            statusCode: ProblemTypes.StatusFor(error.Type),
            type: ProblemTypes.ForError(error.Type));
    }
}
```

`TypedResults.Problem` y `ValidationProblem` escriben a través de `IProblemDetailsService` cuando está registrado,
así que el `CustomizeProblemDetails` de abajo se aplica a todas las respuestas de error, también a las de los manejadores de excepciones.

### 11.4 Registro: ProblemDetails, status code pages y manejadores de excepciones

```csharp
// Acme.Shared.Api/SharedApiExtensions.cs  (error-handling part)
using System.Diagnostics;
using Acme.Shared.Api.Exceptions;
using Acme.Shared.Api.Results;
using Acme.Shared.Contracts.Traceability;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;

namespace Acme.Shared.Api;

public static partial class SharedApiExtensions
{
    public static IServiceCollection AddAcmeExceptionHandling(this IServiceCollection services)
    {
        services.AddProblemDetails(options => options.CustomizeProblemDetails = context =>
        {
            var httpContext = context.HttpContext;
            var problem = context.ProblemDetails;

            // Normalize any framework-produced type (RFC links, null) into our taxonomy (R-021).
            if (problem.Type is null || !problem.Type.StartsWith(ProblemTypes.Base, StringComparison.Ordinal))
            {
                problem.Type = ProblemTypes.ForStatus(problem.Status ?? httpContext.Response.StatusCode);
            }

            problem.Instance ??= httpContext.Request.Path;

            var correlationId = httpContext.Items[CorrelationId.HeaderName] as string;
            if (!string.IsNullOrEmpty(correlationId))
            {
                problem.Extensions["correlationId"] = correlationId;
            }

            problem.Extensions["traceId"] = Activity.Current?.TraceId.ToString() ?? httpContext.TraceIdentifier;
        });

        // Order matters: expected failures first (400, 403), then everything else (500 + telemetry).
        services.AddExceptionHandler<ValidationExceptionHandler>();
        services.AddExceptionHandler<PermissionDeniedExceptionHandler>();
        services.AddExceptionHandler<UnhandledExceptionTelemetryHandler>();
        return services;
    }

    /// <summary>Exception handler + ProblemDetails bodies for empty 401/403/404 responses.</summary>
    public static IApplicationBuilder UseAcmeExceptionHandling(this IApplicationBuilder app)
    {
        app.UseExceptionHandler();
        app.UseStatusCodePages();
        return app;
    }
}
```

```csharp
// Acme.Shared.Api/Exceptions/ValidationExceptionHandler.cs
using Acme.Shared.Api.Results;
using Acme.Shared.Application.Validation;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;

namespace Acme.Shared.Api.Exceptions;

/// <summary>Maps ValidationFailedException (Errors = ValidationFailure(Member, Message, Code?)) to a 400 validation problem.</summary>
internal sealed class ValidationExceptionHandler(IProblemDetailsService problemDetailsService) : IExceptionHandler
{
    private const string UnattributedMemberKey = "$";

    public async ValueTask<bool> TryHandleAsync(HttpContext httpContext, Exception exception, CancellationToken ct)
    {
        if (exception is not ValidationFailedException validation)
        {
            return false;
        }

        var errors = validation.Errors
            .GroupBy(e => string.IsNullOrEmpty(e.Member) ? UnattributedMemberKey : e.Member)
            .ToDictionary(g => g.Key, g => g.Select(e => e.Message).ToArray());

        httpContext.Response.StatusCode = StatusCodes.Status400BadRequest;

        return await problemDetailsService.TryWriteAsync(new ProblemDetailsContext
        {
            HttpContext = httpContext,
            Exception = exception,
            ProblemDetails = new HttpValidationProblemDetails(errors)
            {
                Type = ProblemTypes.Validation,
                Title = "Validation failed",
                Status = StatusCodes.Status400BadRequest,
            },
        }).ConfigureAwait(false);
    }
}
```

```csharp
// Acme.Shared.Api/Exceptions/PermissionDeniedExceptionHandler.cs
using Acme.Shared.Api.Results;
using Acme.Shared.Application.Authorization;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Acme.Shared.Api.Exceptions;

/// <summary>Maps PermissionDeniedException (dispatch-level authorization, see 02) to a 403 problem.</summary>
internal sealed class PermissionDeniedExceptionHandler(IProblemDetailsService problemDetailsService) : IExceptionHandler
{
    public async ValueTask<bool> TryHandleAsync(HttpContext httpContext, Exception exception, CancellationToken ct)
    {
        if (exception is not PermissionDeniedException)
        {
            return false;
        }

        httpContext.Response.StatusCode = StatusCodes.Status403Forbidden;

        return await problemDetailsService.TryWriteAsync(new ProblemDetailsContext
        {
            HttpContext = httpContext,
            Exception = exception,
            ProblemDetails = new ProblemDetails
            {
                Type = ProblemTypes.Forbidden,
                Title = "Forbidden",
                Status = StatusCodes.Status403Forbidden,
            },
        }).ConfigureAwait(false);
    }
}
```

```csharp
// Acme.Shared.Api/Exceptions/UnhandledExceptionTelemetryHandler.cs
using Acme.Shared.Api.Observability;
using Acme.Shared.Api.Results;
using Acme.Shared.Contracts.Observability;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;

namespace Acme.Shared.Api.Exceptions;

/// <summary>Last-resort handler: records the fault once (span + native issue + log) and returns a generic 500.</summary>
internal sealed class UnhandledExceptionTelemetryHandler(
    ITracer tracer,
    INativeErrorReporter nativeErrorReporter,
    IAppLogger<UnhandledExceptionTelemetryHandler> logger,
    IProblemDetailsService problemDetailsService) : IExceptionHandler
{
    public async ValueTask<bool> TryHandleAsync(HttpContext httpContext, Exception exception, CancellationToken ct)
    {
        if (exception is not IExpectedFailure)
        {
            // Singleton handler: never inject scoped services; read per-request data from HttpContext.
            var correlationId = httpContext.Items[Contracts.Traceability.CorrelationId.HeaderName] as string ?? string.Empty;

            tracer.RecordException(exception);
            nativeErrorReporter.Report(exception);
            logger.Error(
                exception,
                "Unhandled exception processing request",
                ("http.route", httpContext.Request.Path.Value ?? string.Empty),
                (AcmeTags.CorrelationId, correlationId));
        }

        httpContext.Response.StatusCode = StatusCodes.Status500InternalServerError;

        return await problemDetailsService.TryWriteAsync(new ProblemDetailsContext
        {
            HttpContext = httpContext,
            Exception = exception,
            ProblemDetails = new ProblemDetails
            {
                Type = ProblemTypes.Internal,
                Title = "An unexpected error occurred.",
                Status = StatusCodes.Status500InternalServerError,
            },
        }).ConfigureAwait(false);
    }
}
```

Tabla de códigos de estado:

| Origen | HTTP | `type` |
|---|---|---|
| `Result` correcto | 204 | — |
| `Result<T>` correcto | 200 | — |
| `ValidationFailedException` o `Error.Validation` | 400 | `validation` (con `errors`) |
| `Error.NotFound` | 404 | `not-found` |
| `Error.Conflict` | 409 | `conflict` |
| `Error.Forbidden` o `PermissionDeniedException` | 403 | `forbidden` |
| `Error.NotImplemented` (slice aún sin migrar) | 501 | `not-implemented` |
| `Error.Failure` u otro | 500 | `internal` |
| Sin token o token inválido | 401 | `unauthorized` (normalizado) |
| Política no cumplida | 403 | `forbidden` (normalizado) |
| Excepción no controlada | 500 | `internal` |

Ejemplos de cuerpo:

```json
{
  "type": "https://errors.acme.example/validation",
  "title": "Validation failed",
  "status": 400,
  "instance": "/api/v1/orders",
  "errors": {
    "customerId": ["CustomerId is required."],
    "lines": ["An order needs at least one line."]
  },
  "correlationId": "5b1d0c9e2f8a4e6f9b7a1c3d2e4f6a8b",
  "traceId": "4bf92f3577b34da6a3ce929d0e0e4736"
}
```

```json
{
  "type": "https://errors.acme.example/not-found",
  "title": "orders.not_found",
  "detail": "Order 3fa85f64-5717-4562-b3fc-2c963f66afa6 does not exist.",
  "status": 404,
  "instance": "/api/v1/orders/3fa85f64-5717-4562-b3fc-2c963f66afa6",
  "correlationId": "5b1d0c9e2f8a4e6f9b7a1c3d2e4f6a8b",
  "traceId": "4bf92f3577b34da6a3ce929d0e0e4736"
}
```

---

## 12. Observabilidad base

**Nivel 1.** Decisiones y motivos:

- **Los puertos son la frontera de compilación.** Las interfaces `IAppLogger<T>`, `ITracer` e `IMetrics` están en
  `Acme.Shared.Contracts.Observability`, y ningún módulo referencia ActivitySource, Meter, OpenTelemetry, Sentry ni
  Azure Monitor. Así, cambiar de backend de telemetría es solo un cambio de configuración.
- **`ObservabilityPipelineBehavior`** da a cada handler un span, una métrica de duración, una métrica de fallos y un
  log, sin código repetido (el código está en `02`; en 12.4 se describe la versión corregida).
- **Correlación:** el `X-Correlation-Id` se acepta si viene en la petición y se genera si no. Se devuelve en **todas**
  las respuestas, se guarda como baggage de la `Activity`, aparece en los logs y en ProblemDetails, y se copia en los
  mensajes de outbox para que el worker restaure el contexto de traza.
- **Tags estándar** definidos como constantes, nunca como cadenas sueltas.
- **Exportadores multi-sink** configurables (`Console`, `Aspire`, `Sentry`, `ApplicationInsights`), varios a la vez.
  La configuración inválida **falla al arrancar**. Se descartaron un único string `ExporterKind` (no modela la
  convivencia de dos backends durante una transición) y un booleano `DualExport` (solo modela un par concreto).
- `Acme.ServiceDefaults` solo define el pipeline base, sin exportadores. Los exportadores los añade
  `AddAcmeObservability`, y así no se añaden dos veces.

### 12.1 Puertos

```csharp
// Acme.Shared.Contracts/Observability/IAppLogger.cs
namespace Acme.Shared.Contracts.Observability;

/// <summary>Structured logging port. Messages are stable, low-cardinality descriptors; variable data goes in tags.</summary>
public interface IAppLogger<out TCategory>
{
    void Info(string message, params (string Key, object? Value)[] tags);
    void Warn(string message, params (string Key, object? Value)[] tags);
    void Error(Exception? exception, string message, params (string Key, object? Value)[] tags);
}
```

```csharp
// Acme.Shared.Contracts/Observability/ITracer.cs
namespace Acme.Shared.Contracts.Observability;

public interface ITracer
{
    /// <summary>Starts a span; dispose the returned scope to close it.</summary>
    ObservabilityScope StartSpan(string name, params (string Key, object? Value)[] tags);

    /// <summary>Sets a tag on the current span (no-op when none).</summary>
    void SetTag(string key, object? value);

    /// <summary>Marks the current span failed. NEVER call it for IExpectedFailure.</summary>
    void RecordException(Exception exception);
}

public readonly struct ObservabilityScope(IDisposable? span) : IDisposable
{
    private readonly IDisposable? _span = span;

    public void Dispose() => _span?.Dispose();
}
```

```csharp
// Acme.Shared.Contracts/Observability/IMetrics.cs
namespace Acme.Shared.Contracts.Observability;

/// <summary>Metrics port. Tag values MUST be low-cardinality (never ids, GUIDs, user ids, free text).</summary>
public interface IMetrics
{
    void Increment(string name, params (string Key, object? Value)[] tags);
    void RecordDuration(string name, TimeSpan elapsed, params (string Key, object? Value)[] tags);
}
```

```csharp
// Acme.Shared.Contracts/Observability/IExpectedFailure.cs
namespace Acme.Shared.Contracts.Observability;

/// <summary>Marker for expected (business) failures: excluded from error telemetry everywhere.</summary>
public interface IExpectedFailure;
```

```csharp
// Acme.Shared.Contracts/Observability/AcmeTags.cs
namespace Acme.Shared.Contracts.Observability;

public static class AcmeTags
{
    public const string Prefix = "acme.";

    public const string CorrelationId = Prefix + "correlation_id";
    public const string OperationId = Prefix + "operation_id";
    public const string Module = Prefix + "module";
    public const string RequestType = Prefix + "request_type";
    public const string ResultCategory = Prefix + "result_category";
    public const string CommandClassification = Prefix + "command_classification";
    public const string IdempotencyOutcome = Prefix + "idempotency_outcome";
    public const string OutboxMessageType = Prefix + "outbox_message_type";
    public const string OutboxStatus = Prefix + "outbox_status";
    public const string OutboxAttempt = Prefix + "outbox_attempt";
    public const string ExternalSystem = "external.system";
    public const string ExternalOperation = "external.operation";
    public const string ExternalOutcome = "external.outcome";

    public static (string Key, object? Value) Tag(string suffix, object? value) => (Prefix + suffix, value);
}
```

```csharp
// Acme.Shared.Contracts/Traceability/CorrelationId.cs
namespace Acme.Shared.Contracts.Traceability;

public readonly record struct CorrelationId(string Value)
{
    public const string HeaderName = "X-Correlation-Id";

    public static CorrelationId New() => new(Guid.NewGuid().ToString("N"));

    public static CorrelationId From(string? value) =>
        string.IsNullOrWhiteSpace(value) || value.Length > 128 ? New() : new CorrelationId(value);

    public override string ToString() => Value;
}
```

### 12.2 Implementaciones (en `Acme.Shared.Api/Observability`)

```csharp
// AppLogger.cs
using System.Collections;
using Acme.Shared.Contracts.Observability;
using Microsoft.Extensions.Logging;

namespace Acme.Shared.Api.Observability;

public sealed class AppLogger<TCategory>(ILogger<TCategory> logger) : IAppLogger<TCategory>
{
    public void Info(string message, params (string Key, object? Value)[] tags) =>
        logger.Log(LogLevel.Information, default, new LogState(message, tags), null, LogState.Format);

    public void Warn(string message, params (string Key, object? Value)[] tags) =>
        logger.Log(LogLevel.Warning, default, new LogState(message, tags), null, LogState.Format);

    public void Error(Exception? exception, string message, params (string Key, object? Value)[] tags) =>
        logger.Log(LogLevel.Error, default, new LogState(message, tags), exception, LogState.Format);

    /// <summary>
    /// MUST be IReadOnlyList&lt;KeyValuePair&lt;string, object?&gt;&gt;: the OpenTelemetry log exporter only lifts
    /// structured attributes from that shape. Last entry is {OriginalFormat} (logging convention).
    /// </summary>
    private readonly struct LogState : IReadOnlyList<KeyValuePair<string, object?>>
    {
        private const string OriginalFormatKey = "{OriginalFormat}";
        private readonly string _message;
        private readonly KeyValuePair<string, object?>[] _attributes;

        public LogState(string message, (string Key, object? Value)[] tags)
        {
            _message = message;
            _attributes = new KeyValuePair<string, object?>[tags.Length + 1];
            for (var i = 0; i < tags.Length; i++)
            {
                _attributes[i] = new KeyValuePair<string, object?>(tags[i].Key, tags[i].Value);
            }

            _attributes[tags.Length] = new KeyValuePair<string, object?>(OriginalFormatKey, message);
        }

        public int Count => _attributes.Length;

        public KeyValuePair<string, object?> this[int index] => _attributes[index];

        public static string Format(LogState state, Exception? exception) => state._message;

        public IEnumerator<KeyValuePair<string, object?>> GetEnumerator() =>
            ((IEnumerable<KeyValuePair<string, object?>>)_attributes).GetEnumerator();

        IEnumerator IEnumerable.GetEnumerator() => _attributes.GetEnumerator();
    }
}
```

```csharp
// ActivityTracer.cs
using System.Diagnostics;
using Acme.Shared.Contracts.Observability;

namespace Acme.Shared.Api.Observability;

public sealed class ActivityTracer : ITracer, IDisposable
{
    public const string SourceName = "Acme";

    private readonly ActivitySource _source = new(SourceName);

    public ObservabilityScope StartSpan(string name, params (string Key, object? Value)[] tags)
    {
        var activity = _source.StartActivity(name, ActivityKind.Internal);
        if (activity is not null)
        {
            foreach (var (key, value) in tags)
            {
                activity.SetTag(key, value);
            }
        }

        return new ObservabilityScope(activity);
    }

    public void SetTag(string key, object? value) => Activity.Current?.SetTag(key, value);

    public void RecordException(Exception exception)
    {
        var activity = Activity.Current;
        if (activity is null)
        {
            return;
        }

        activity.AddException(exception);
        activity.SetStatus(ActivityStatusCode.Error, exception.Message);
    }

    public void Dispose() => _source.Dispose();
}
```

```csharp
// MeterMetrics.cs
using System.Collections.Concurrent;
using System.Diagnostics.Metrics;
using Acme.Shared.Contracts.Observability;

namespace Acme.Shared.Api.Observability;

public sealed class MeterMetrics : IMetrics, IDisposable
{
    public const string MeterName = "Acme";

    private readonly Meter _meter = new(MeterName);
    private readonly ConcurrentDictionary<string, Counter<long>> _counters = new();
    private readonly ConcurrentDictionary<string, Histogram<double>> _histograms = new();

    public void Increment(string name, params (string Key, object? Value)[] tags) =>
        _counters.GetOrAdd(name, n => _meter.CreateCounter<long>(n)).Add(1, ToTags(tags));

    public void RecordDuration(string name, TimeSpan elapsed, params (string Key, object? Value)[] tags) =>
        _histograms.GetOrAdd(name, n => _meter.CreateHistogram<double>(n, "ms"))
            .Record(elapsed.TotalMilliseconds, ToTags(tags));

    private static KeyValuePair<string, object?>[] ToTags((string Key, object? Value)[] tags) =>
        Array.ConvertAll(tags, t => new KeyValuePair<string, object?>(t.Key, t.Value));

    public void Dispose() => _meter.Dispose();
}
```

```csharp
// INativeErrorReporter.cs — the single controlled path that creates native issues (e.g. Sentry)
namespace Acme.Shared.Api.Observability;

public interface INativeErrorReporter
{
    void Report(Exception exception);
}

public sealed class NullNativeErrorReporter : INativeErrorReporter
{
    public void Report(Exception exception)
    {
    }
}

internal sealed class SentryNativeErrorReporter : INativeErrorReporter
{
    public void Report(Exception exception) => Sentry.SentrySdk.CaptureException(exception);
}
```

### 12.3 Middleware de correlación

```csharp
// Acme.Shared.Api/Correlation/CorrelationIdMiddleware.cs
using System.Diagnostics;
using Acme.Shared.Contracts.Observability;
using Acme.Shared.Contracts.Traceability;
using Microsoft.AspNetCore.Http;

namespace Acme.Shared.Api.Correlation;

public sealed class CorrelationIdMiddleware(RequestDelegate next)
{
    public Task InvokeAsync(HttpContext context)
    {
        var correlationId = CorrelationId.From(context.Request.Headers[CorrelationId.HeaderName].ToString());

        context.Items[CorrelationId.HeaderName] = correlationId.Value;   // single source for later middleware
        Activity.Current?.SetBaggage(CorrelationId.HeaderName, correlationId.Value);
        Activity.Current?.SetTag(AcmeTags.CorrelationId, correlationId.Value);

        context.Response.OnStarting(() =>
        {
            context.Response.Headers[CorrelationId.HeaderName] = correlationId.Value;   // echoed on ALL responses
            return Task.CompletedTask;
        });

        return next(context);
    }
}
```

`RequestContextMiddleware`, que rellena `IRequestContext` reutilizando ese valor, y las fronteras de confianza de las
cabeceras se describen en `02-dispatcher-y-pipeline.md`. Para propagar la correlación a llamadas HTTP salientes se usa
un `DelegatingHandler` registrado en el cliente tipado (ver `04`).

### 12.4 Behavior de observabilidad

El código canónico de `ObservabilityPipelineBehavior` está en `02-dispatcher-y-pipeline.md` §8 y no se duplica aquí.
Lo que debe cumplir:

- Es el behavior **más externo**. Abre un span `<Module>.<RequestType>` con los tags de módulo, tipo de petición y
  `correlation_id`. El módulo se deduce del namespace `Acme.Modules.<Module>.…`.
- Registra la **categoría real del resultado** (`success`, `validation`, `not_found`, `conflict`, `forbidden`,
  `not_implemented`, `failure`, `exception`). **Un `Result` fallido no cuenta como éxito.**
- Mide la duración siempre, también cuando hay una excepción.
- Las excepciones `IExpectedFailure` se registran con su categoría, pero nunca como error en la traza.
- Solo las excepciones técnicas llaman a `ITracer.RecordException`. El behavior relanza siempre y nunca se traga una excepción.

Métricas mínimas: `acme.dispatch.duration` (histograma en ms; tags de módulo, tipo de petición y categoría de
resultado) y `acme.dispatch.failures` (contador con los mismos tags). Las de outbox y sistemas externos están en `04`.

### 12.5 Cableado de exportadores multi-sink

```csharp
// Acme.Shared.Api/Observability/ObservabilityOptions.cs
namespace Acme.Shared.Api.Observability;

public sealed class ObservabilityOptions
{
    public const string SectionName = "Observability";

    /// <summary>Non-empty, known values, no duplicates (validated on start). Use ["Console"] for log-only.</summary>
    public List<ObservabilityExporter> Sinks { get; set; } = [];

    /// <summary>NAME of the environment variable holding the Sentry DSN (never the DSN itself).</summary>
    public string? SentryDsnSecretRef { get; set; }

    /// <summary>NAME of the environment variable holding the Azure Monitor connection string.</summary>
    public string? AzureMonitorConnectionStringSecretRef { get; set; }
}

public enum ObservabilityExporter
{
    Console = 0,
    Aspire = 1,
    Sentry = 2,
    ApplicationInsights = 3,
}
```

```csharp
// Acme.Shared.Api/Observability/ObservabilityServiceCollectionExtensions.cs
using Acme.Shared.Contracts.Observability;
using Azure.Monitor.OpenTelemetry.Exporter;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Sentry;
using Sentry.OpenTelemetry;

namespace Acme.Shared.Api.Observability;

public static class ObservabilityServiceCollectionExtensions
{
    private const string OtlpEndpointKey = "OTEL_EXPORTER_OTLP_ENDPOINT";

    public static IHostApplicationBuilder AddAcmeObservability(this IHostApplicationBuilder builder)
    {
        var services = builder.Services;
        var configuration = builder.Configuration;

        services.AddOptions<ObservabilityOptions>()
            .Bind(configuration.GetSection(ObservabilityOptions.SectionName))
            .Validate(o => o.Sinks.Count > 0, "Observability:Sinks must declare at least one sink (use [\"Console\"] for log-only).")
            .Validate(o => o.Sinks.All(s => Enum.IsDefined(s)), "Observability:Sinks contains an unknown exporter.")
            .Validate(o => o.Sinks.Distinct().Count() == o.Sinks.Count, "Observability:Sinks must not contain duplicates.")
            .Validate(o => !o.Sinks.Contains(ObservabilityExporter.Aspire) || !string.IsNullOrWhiteSpace(configuration[OtlpEndpointKey]),
                $"Sink 'Aspire' requires {OtlpEndpointKey}.")
            .Validate(o => !o.Sinks.Contains(ObservabilityExporter.Sentry) || !string.IsNullOrWhiteSpace(ResolveSecret(o.SentryDsnSecretRef)),
                "Sink 'Sentry' requires SentryDsnSecretRef to resolve to a value.")
            .Validate(o => !o.Sinks.Contains(ObservabilityExporter.ApplicationInsights) || !string.IsNullOrWhiteSpace(ResolveSecret(o.AzureMonitorConnectionStringSecretRef)),
                "Sink 'ApplicationInsights' requires AzureMonitorConnectionStringSecretRef to resolve to a value.")
            .ValidateOnStart();

        services.AddSingleton(typeof(IAppLogger<>), typeof(AppLogger<>));
        services.AddSingleton<ITracer, ActivityTracer>();
        services.AddSingleton<IMetrics, MeterMetrics>();
        services.AddSingleton<INativeErrorReporter, NullNativeErrorReporter>();

        var otel = services.AddOpenTelemetry()
            .WithTracing(t => t.AddSource(ActivityTracer.SourceName))
            .WithMetrics(m => m.AddMeter(MeterMetrics.MeterName));

        var options = configuration.GetSection(ObservabilityOptions.SectionName).Get<ObservabilityOptions>() ?? new();

        foreach (var sink in options.Sinks.Distinct())
        {
            switch (sink)
            {
                case ObservabilityExporter.Aspire when Uri.TryCreate(configuration[OtlpEndpointKey], UriKind.Absolute, out var endpoint):
                    otel.WithTracing(t => t.AddOtlpExporter(o => o.Endpoint = endpoint))
                        .WithMetrics(m => m.AddOtlpExporter(o => o.Endpoint = endpoint));
                    builder.Logging.AddOpenTelemetry(l => l.AddOtlpExporter(o => o.Endpoint = endpoint));
                    break;

                case ObservabilityExporter.Sentry when ResolveSecret(options.SentryDsnSecretRef) is { Length: > 0 } dsn:
                    services.AddSingleton(new SentrySdkLifetime(SentrySdk.Init(o => ConfigureSentry(o, dsn))));
                    otel.WithTracing(t => t.AddSentry());
                    services.AddSingleton<INativeErrorReporter, SentryNativeErrorReporter>();
                    break;

                case ObservabilityExporter.ApplicationInsights when ResolveSecret(options.AzureMonitorConnectionStringSecretRef) is { Length: > 0 } cs:
                    otel.WithTracing(t => t.AddAzureMonitorTraceExporter(o => o.ConnectionString = cs))
                        .WithMetrics(m => m.AddAzureMonitorMetricExporter(o => o.ConnectionString = cs));
                    builder.Logging.AddOpenTelemetry(l => l.AddAzureMonitorLogExporter(o => o.ConnectionString = cs));
                    break;

                case ObservabilityExporter.Console:
                    break;   // explicit log-only
            }
        }

        return builder;
    }

    private static void ConfigureSentry(SentryOptions options, string dsn)
    {
        options.Dsn = dsn;
        options.UseOpenTelemetry();                        // correlation only, via the existing pipeline
        options.DisableAppDomainUnhandledExceptionCapture();
        options.DisableUnobservedTaskExceptionCapture();   // issues only via INativeErrorReporter
        options.AutoSessionTracking = false;
        options.SendDefaultPii = false;                    // privacy wins over richness
        options.MaxBreadcrumbs = 0;
        options.SetBeforeSend(static (sentryEvent, _) =>
        {
            sentryEvent.ServerName = null;
            sentryEvent.User.Id = null;
            sentryEvent.User.Email = null;
            sentryEvent.User.Username = null;
            sentryEvent.User.IpAddress = null;
            return sentryEvent;
        });
    }

    private static string? ResolveSecret(string? secretRef) =>
        string.IsNullOrWhiteSpace(secretRef) ? null : Environment.GetEnvironmentVariable(secretRef);
}

/// <summary>Disposed by DI on shutdown so Sentry flushes.</summary>
public sealed class SentrySdkLifetime(IDisposable sentry) : IDisposable
{
    public void Dispose() => sentry.Dispose();
}
```

Si solo usas Aspire u OTLP, elimina los bloques de Sentry y Azure Monitor y sus paquetes: el resto no cambia.

Configuración por entorno:

```json
// appsettings.Development.json
{ "Observability": { "Sinks": [ "Aspire" ] } }

// appsettings.Production.json — two backends at once during a migration; dropping one is a config edit
{
  "Observability": {
    "Sinks": [ "Sentry", "ApplicationInsights" ],
    "SentryDsnSecretRef": "ACME_SENTRY_DSN",
    "AzureMonitorConnectionStringSecretRef": "ACME_AZURE_MONITOR_CONNECTION_STRING"
  }
}
```

### 12.6 ServiceDefaults (Aspire)

```csharp
// Acme.ServiceDefaults/Extensions.cs
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Logging;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Microsoft.Extensions.Hosting;

public static class Extensions
{
    public static IHostApplicationBuilder AddServiceDefaults(this IHostApplicationBuilder builder)
    {
        builder.ConfigureOpenTelemetry();
        builder.Services.AddHealthChecks().AddCheck("self", () => HealthCheckResult.Healthy(), ["live"]);
        builder.Services.AddServiceDiscovery();
        builder.Services.ConfigureHttpClientDefaults(http =>
        {
            http.AddStandardResilienceHandler();
            http.AddServiceDiscovery();
        });
        return builder;
    }

    public static IHostApplicationBuilder ConfigureOpenTelemetry(this IHostApplicationBuilder builder)
    {
        builder.Logging.AddOpenTelemetry(logging =>
        {
            logging.IncludeFormattedMessage = true;
            logging.IncludeScopes = true;
        });

        builder.Services.AddOpenTelemetry()
            .WithMetrics(m => m.AddAspNetCoreInstrumentation().AddHttpClientInstrumentation().AddRuntimeInstrumentation())
            .WithTracing(t => t.AddAspNetCoreInstrumentation().AddHttpClientInstrumentation());

        // Exporters are attached ONLY by AddAcmeObservability (no double attach).
        return builder;
    }
}
```

### 12.7 Política de logs, métricas y trazas

| Evento | Nivel |
|---|---|
| Entrada a un handler | Debug |
| Handler correcto o fallo esperado (validación, no encontrado, conflicto) | Information |
| `Result` con `Error.Failure` | Warning |
| 401, 403 o autorización denegada | Warning |
| Error técnico o excepción no controlada | Error |
| Llamada externa: éxito Information · reintentable Warning · no reintentable Error · resultado desconocido Warning | — |
| Outbox: encolado o entregado Information · reintento Warning · *poison* Error | — |
| Configuración inválida al arrancar | Critical (y el proceso termina) |

**Nunca se registra:** tokens, contraseñas, cuerpos completos de petición o respuesta, payloads externos en crudo,
nombres, emails, direcciones o teléfonos de clientes, ni contenido de documentos o ficheros (ni bytes ni base64).
**Sí se puede registrar:** ids numéricos de entidad o usuario, ids de dispositivo, tipos de operación, categorías de
resultado y códigos de error. `Accept-Language` y el id de dispositivo nunca van en tags de métricas.

Las trazas cubren el recorrido cliente → API → handler → EF → HTTP saliente. Un sistema externo opaco cierra la traza
en el span del `HttpClient`. Nivel de log por defecto en producción: Information.

### 12.8 Health checks

```csharp
// Acme.Shared.Api/Health/HealthChecksExtensions.cs
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using Microsoft.AspNetCore.Routing;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Acme.Shared.Api.Health;

public static class HealthChecksExtensions
{
    public static IServiceCollection AddAcmeHealthChecks(this IServiceCollection services, IConfiguration configuration)
    {
        var connectionString = configuration.GetConnectionString("Default")
            ?? throw new InvalidOperationException("ConnectionStrings:Default is required for the readiness check.");

        services.AddHealthChecks()
            .AddAsyncCheck("database", async ct =>
            {
                try
                {
                    await using var connection = new SqlConnection(connectionString);
                    await connection.OpenAsync(ct);
                    await using var command = connection.CreateCommand();
                    command.CommandText = "SELECT 1";
                    await command.ExecuteScalarAsync(ct);
                    return HealthCheckResult.Healthy();
                }
                catch (Exception ex)
                {
                    return HealthCheckResult.Unhealthy("Database unreachable.", ex);
                }
            }, tags: ["ready"], timeout: TimeSpan.FromSeconds(5));

        return services;
    }

    public static IEndpointRouteBuilder MapAcmeHealthChecks(this IEndpointRouteBuilder endpoints)
    {
        endpoints.MapHealthChecks("/health/live", new HealthCheckOptions { Predicate = c => c.Tags.Contains("live") })
            .AllowAnonymous().WithGroupName("operational");
        endpoints.MapHealthChecks("/health/ready", new HealthCheckOptions { Predicate = c => c.Tags.Contains("ready") })
            .AllowAnonymous().WithGroupName("operational");
        endpoints.MapHealthChecks("/health")
            .AllowAnonymous().WithGroupName("operational");
        return endpoints;
    }
}
```

- `/health/live`: el proceso está vivo y no se comprueba ninguna dependencia. Es la sonda *liveness*.
- `/health/ready`: dependencias necesarias para servir tráfico (BD, el worker si es obligatorio, etc.). Es la sonda *readiness*.
- `/health`: vista agregada. Opcionalmente, `/health/diagnostics` para soporte (alcanzabilidad de los metadatos del
  proveedor OIDC, profundidad de colas, claves de configuración presentes, nunca sus valores). No se usa para enrutar.
- Solo se añade un check de un sistema externo si ese sistema tiene un endpoint de estado seguro y sin efectos.

---

## 13. Despliegue y ejecución

### 13.1 Modelo de procesos · Nivel 2 / Nivel 3

```text
Acme.AppHost (Aspire, desarrollo local)
 ├── acme-api     → Acme.Api: grupos de rutas por módulo; encola mensajes de outbox en la UoW del negocio; NO despacha
 └── acme-worker  → Acme.WorkerHost: WebApplication con SOLO /health/live y /health/ready;
                    BackgroundService que reclama mensajes (lease SQL atómico), handlers tipados por tipo de mensaje,
                    purgas en hosted services separados y aislados de fallos; misma BD
```

- **Un único worker compartido.** Un slice nuevo registra un handler, nunca crea otro worker.
- **Motivo de separarlo pronto:** reiniciar, redesplegar y escalar el procesamiento de efectos de forma independiente.
  El núcleo del outbox (`Acme.Shared.Outbox`) no depende del host, así que extraerlo no cambia la lógica.
- **Orden de despliegue:** el worker tiene que estar vivo para entregar efectos. Despliégalo a la vez que la API o antes.
- Detalle del worker y de sus opciones (`OutboxWorker:*`) en `04-outbox-e-idempotencia.md`. Los `Program.cs` completos
  están en `05`.

```csharp
// Acme.AppHost/AppHost.cs  (project created with: dotnet new aspire-apphost)
var builder = DistributedApplication.CreateBuilder(args);

var sql = builder.AddSqlServer("sql").AddDatabase("Default");

var api = builder.AddProject<Projects.Acme_Api>("acme-api")
    .WithReference(sql)
    .WaitFor(sql);

builder.AddProject<Projects.Acme_WorkerHost>("acme-worker")
    .WithReference(sql)
    .WaitFor(sql);

builder.Build().Run();
```

El AppHost inyecta `OTEL_EXPORTER_OTLP_ENDPOINT` y la cadena de conexión `ConnectionStrings:Default`, por eso el sink
`Aspire` funciona sin más configuración. Si usas una BD ya existente en local, sustituye `AddSqlServer` por
`builder.AddConnectionString("Default")`.

### 13.2 Esqueleto del `Program.cs` de la API (orden obligatorio)

La versión completa está en `05-modulo-de-ejemplo-y-composicion.md`; aquí se fija el orden:

```csharp
// Acme.Api/Program.cs
var builder = WebApplication.CreateBuilder(args);

StartupConfigurationValidator.Validate(builder.Configuration, builder.Environment);   // 1. fail fast, FIRST
builder.AddServiceDefaults();                                                       // 2. OTel base pipeline
builder.AddAcmeObservability();                                                     // 3. ports + sinks
builder.Services.AddAcmeApi(builder.Configuration, builder.Environment);            // 4. everything else (testable)

var app = builder.Build();

app.UseAcmeExceptionHandling();   // exception handler + status code pages, outermost
app.UseAcmeCorrelation();         // X-Correlation-Id
app.UseAcmeRequestContext();      // after correlation (reuses its value)
app.UseAcmeAuthentication();      // UseAuthentication → UseAuthorization → CurrentUserContextMiddleware
app.MapAcmeHealthChecks();
app.UseAcmeOpenApi(AcmeModules.All, app.Configuration);
foreach (var module in AcmeModules.All) module.MapEndpoints(app);

// R-010: NO EF migrations are applied at startup.
app.Run();

public partial class Program;   // WebApplicationFactory<Program> in integration tests
```

`AddAcmeApi` es un método público para que los tests de arquitectura inspeccionen **el registro real** (orden del
pipeline, políticas). Su forma, alineada con `02-dispatcher-y-pipeline.md` §7:

```csharp
// Acme.Api/ApiServiceRegistration.cs
namespace Acme.Api;

public static class AcmeModules
{
    /// <summary>Adding a module = one line here.</summary>
    public static readonly IReadOnlyList<IModule> All =
        [new OrdersModule(), new DocumentArchiveModule(), new FileStorageModule()];
}

public static class ApiServiceRegistration
{
    public static IServiceCollection AddAcmeApi(
        this IServiceCollection services, IConfiguration configuration, IHostEnvironment environment)
    {
        services.AddAcmeApiVersioning();
        services.AddAcmeRequestContext();                       // see 02
        services.AddAcmeCurrentUser();                          // see 02
        services.AddAcmeAuthentication(configuration, environment);
        services.AddAuthorizationModule();
        services.AddAcmeAuthorizationPolicies(
            AcmeModules.All.OfType<IProvidesAuthorizationPolicies>().SelectMany(m => m.GetPolicies())
                .Concat(AcmePolicies.GeneralPolicies).ToArray());
        services.AddAcmeExceptionHandling();
        services.AddAcmeDispatch();                             // handler scanning, see 02
        services.AddAcmeHealthChecks(configuration);
        services.AddAcmeOpenApi(AcmeModules.All, configuration);

        foreach (var module in AcmeModules.All)
        {
            module.RegisterServices(services);
        }

        // + host-only concrete wiring (Dapper executors, EF persistence, outbox producer): see 03/04/05

        services.AddAcmePipeline(pipeline => pipeline          // called EXACTLY once; order fixed by stage
            .UseObservability()
            .UseValidation()
            .UseAuthorization()
            .UseIdempotency()      // Level 3
            .UseTransaction()
            .UseOutboxEnqueue());  // Level 3

        return services;
    }
}
```

### 13.3 Validación de configuración al arrancar · Nivel 1

```csharp
// Acme.Api/Configuration/StartupConfigurationValidator.cs
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Hosting;

namespace Acme.Api.Configuration;

/// <summary>The host MUST NOT start misconfigured (ADR-0009). Runs before anything else in Program.cs.</summary>
public static class StartupConfigurationValidator
{
    private static readonly string[] RequiredKeys =
    [
        "ConnectionStrings:Default",
        "FileStorage:StorageRoot",
    ];

    /// <summary>OIDC keys; waived only when the dev bypass is active (Development AND flag, both required).</summary>
    private static readonly string[] AuthenticationKeys =
    [
        "Authentication:Authority",
        "Authentication:Audience",
    ];

    public static void Validate(IConfiguration configuration, IHostEnvironment environment)
    {
        ArgumentNullException.ThrowIfNull(configuration);
        ArgumentNullException.ThrowIfNull(environment);

        var devBypassActive = environment.IsDevelopment() && configuration.GetValue<bool>("Auth:DevBypass:Enabled");
        var keys = devBypassActive ? RequiredKeys : [.. RequiredKeys, .. AuthenticationKeys];

        var missing = keys.Where(key => string.IsNullOrWhiteSpace(configuration[key])).ToArray();
        if (missing.Length > 0)
        {
            throw new InvalidOperationException(
                "Startup configuration validation failed. Missing or empty required configuration: " +
                string.Join(", ", missing) +
                ". Provide them via environment variables or the secret store.");
        }

        if (!environment.IsDevelopment() && configuration.GetValue<bool>("Migrations:AutoMigrateOnStartup"))
        {
            throw new InvalidOperationException(
                "Migrations:AutoMigrateOnStartup is only allowed in Development (R-010).");
        }

        if (configuration.GetValue<int?>("Idempotency:Retention:RetentionWindowDays") is < 0)
        {
            throw new InvalidOperationException("Idempotency:Retention:RetentionWindowDays must be >= 0.");
        }
    }
}
```

Las claves de autenticación concretas dependen de tu proveedor OIDC (por ejemplo Entra ID, Auth0 o Keycloak): ajústalas a lo
que lea `AddAcmeAuthentication` (ver `02`). Las opciones con `ValidateOnStart()`, como las de observabilidad o
`FileStorage`, complementan este validador y no lo sustituyen. Los fallos de validación se registran nombrando la
clave que falta y el proceso termina antes de aceptar tráfico.

### 13.4 Capas de configuración y secretos

```text
Capa 1: appsettings.json                   versionado, sin secretos
Capa 2: appsettings.{Environment}.json     versionado, diferencias por entorno (Development / Test / Production)
Capa 3: variables de entorno               secretos inyectados al desplegar (Section__Key)
Capa 4: almacén de secretos (Key Vault…)   misma superficie IConfiguration, vía identidad gestionada
```

Reglas:

- Ningún secreto en ficheros versionados.
- La telemetría usa **referencias** a secretos (nombres de variables de entorno).
- El CI escanea en busca de secretos.
- La cuenta de BD tiene el mínimo privilegio.
- La rotación está documentada.
- Las variables del pipeline van enmascaradas y los grupos de variables de producción tienen permisos restringidos.
- No se versionan ficheros `.env` ni `appsettings.secrets.json`.

### 13.5 Migraciones (lado despliegue) · Nivel 1

```bash
# generate (developer, reviewed in PR)
dotnet ef migrations add AddOrders --project src/Persistence/Acme.Persistence.Migrations --startup-project src/Acme.Api

# CI drift gate (G-09) — fails the build if the model changed without a migration
dotnet ef migrations has-pending-model-changes --project src/Persistence/Acme.Persistence.Migrations --startup-project src/Acme.Api

# TEST: bundle as a blocking pre-deploy step
dotnet ef migrations bundle --project src/Persistence/Acme.Persistence.Migrations --startup-project src/Acme.Api -o efbundle

# PROD: idempotent script, reviewed by the tech lead, after a confirmed backup, behind a manual approval
dotnet ef migrations script --idempotent --project src/Persistence/Acme.Persistence.Migrations --startup-project src/Acme.Api -o migrate.sql
```

| Entorno | Mecanismo | Aprobación |
|---|---|---|
| DEV | `dotnet ef database update`, o auto-migración solo con `Migrations:AutoMigrateOnStartup=true` en `appsettings.Development.json` | Ninguna |
| TEST | Bundle como paso previo bloqueante | Revisión del desarrollador |
| PROD | Script revisado, backup confirmado y aprobación manual | Tech lead |

Las operaciones destructivas (borrar o estrechar columnas, endurecer la nulabilidad, cambiar claves) requieren
aprobación explícita. **El rollback de binarios y el de esquema son historias distintas**: el de esquema es una
restauración desde backup, salvo que exista un `Down()` probado. Cada runbook indica cuál aplica (solo binario,
solo configuración, restaurar BD o *forward-fix*). Si migras una BD existente, la primera migración es una
**baseline** con `Up()` y `Down()` vacíos y un snapshot completo (ver `03`).

### 13.6 Ruta de ejecución por fases y preparación para contenedores

| Fase | Destino | Artefacto | Secretos |
|---|---|---|---|
| 1 | Servidores existentes (por ejemplo IIS o un servicio Windows/Linux), varias instancias tras un balanceador | ZIP | Variables del pipeline como variables de entorno |
| 1.5 | Contenedor (gestionado o Docker) | Imagen | Variables de entorno |
| 2 | Kubernetes (Deployments separados de API y worker, HPA, *rolling updates*) | Imagen y manifiestos | Almacén de secretos vía identidad de carga de trabajo |

Los binarios y el modelo de configuración son los mismos en las tres fases; solo cambia el empaquetado. Con varias
instancias desde el primer día, el reclamo atómico de mensajes del outbox es obligatorio.

**Disciplinas de contenedor (bloqueantes desde la fase 1):**

- Nada de `System.Drawing.Common` fuera de adaptadores aprobados.
- Nada de rutas Windows fijas: usa `Path.Combine`, `Path.GetTempPath` y rutas configuradas.
- Nada de registro de Windows, autenticación Windows/NTLM ni suposiciones de `cmd.exe`.
- Configuración solo vía `IConfiguration`.
- Health checks de ASP.NET Core.

Se vigilan con revisión, escaneo estático y un smoke test de la imagen en CI.

---

## 14. ADRs: decisiones y plantilla

### 14.1 Decisiones de referencia

| ADR | Decisión | Alternativas descartadas (motivo) |
|---|---|---|
| ADR-0001 | Monolito modular, raíz de composición fina, módulos de flujo y compartidos, Clean Architecture por módulo, DDD táctico donde haya invariantes, una BD | N capas (mantiene el acoplamiento), CQRS completo (sobreingeniería), slices planos (acoplamiento oculto), microservicios (BD acoplada, coste operativo) |
| ADR-0002 | Taxonomía de dos tipos, heurísticas, acceso por puertos y límites que pueden evolucionar | Taxonomía plana (vuelve el *God service*), tres tipos con "orquestación" (innecesario) |
| ADR-0003 | `DbContext` de ejecución por módulo, `DbContext` agregado de diseño para migraciones, SQL crudo vía ejecutores, sin fugas de `IQueryable` (ver `03`) | Un contexto gigante (sin propiedad clara), migraciones por módulo (varias autoridades de esquema) |
| ADR-0004 | Minimal APIs por módulo, URL versionada, HTTP aislado en `Shared.Api`, `Result`→ProblemDetails RFC 9457 con taxonomía única | Controladores MVC (descubrimiento global), mezcla MVC + Minimal, mini-hosts, sobre de error propio, cuerpos crudos |
| ADR-0005 | Un handler por operación con mediador propio y pipeline fijo (ver `02`) | MediatR (licencia y política), servicios de aplicación sin pipeline (código transversal repetido) |
| ADR-0006 | Observabilidad OTel-first tras puertos, behavior por handler, correlación, exportadores multi-sink validados al arrancar, captura nativa controlada | Logs como única señal, `ExporterKind` único, *fallback* silencioso, captura automática del SDK (duplica incidencias) |
| ADR-0007 | El proveedor OIDC autentica y la aplicación autoriza con sus tablas de permisos; activación incremental (ver `02`) | Roles o grupos del IdP como autorización de negocio (acopla cada cambio al administrador del IdP), modelo híbrido (dos fuentes de verdad) |
| ADR-0009 | Fases servidor → contenedor → Kubernetes, preparado para contenedores desde el primer día, sin auto-migración, configuración por capas validada | Kubernetes desde el inicio (sin plataforma ni equipo), quedarse atado a IIS |
| ADR-0010 | Efectos externos clasificados: síncrono antes del commit o outbox después (ver `04`) | *Fire-and-forget*, todo síncrono (la transacción depende de terceros) |
| ADR-0012 | Comandos Replayable u OnlineOnly, `operationId` y deduplicación antes de mutar (ver `04`) | Idempotencia ad hoc por handler |
| ADR-0013 | Migración de consultas por riesgo (ver `03`) | Reescritura LINQ indiscriminada |
| ADR-0014 | Un proyecto por módulo; capas verificadas por tests | Cuatro proyectos por módulo (el doble de proyectos para el mismo límite) |
| ADR-0015 | Worker de outbox fuera de proceso desde el inicio; la API encola y el worker despacha | Worker en proceso hasta Kubernetes (impide reiniciar y escalar por separado), un worker por slice |
| ADR-0029 | Puerto `IFileStore` en un módulo compartido, adaptador local en la fase 1 y blob después; claves estables y sobrescritura idempotente | Gestor de ficheros legado que crea solo si no existe y devuelve rutas (no idempotente, no portable a contenedor) |

**Convención:** los refinamientos se registran **dentro** del ADR con una sección `## Amendment (YYYY-MM-DD)`, sin
número nuevo. Un número nuevo solo se usa para un patrón arquitectónico nuevo. Los patrones pequeños y reutilizables
(un módulo de solo lectura por puertos, la propiedad de tablas de infraestructura, la política de OpenAPI por entorno,
la elección de la librería de aserciones) se registran como entradas de `docs/decision-log/`.

### 14.2 Plantilla de ADR

```markdown
# ADR-00NN — <Título>

- Estado: Proposed | Accepted | Deferred | Partially Active | Superseded by ADR-00MM
- Fecha: YYYY-MM-DD
- Alcance: global | módulo <X>
- Responsable de la decisión: <rol>
- Relacionados: ADR-00AA, R-0BB, G-0C

## Contexto
Problema, restricciones y evidencia (HECHO / INFERENCIA / SUPUESTO, con confianza).

## Factores de decisión
- ...

## Decisión
Haremos:
1. ...
No haremos:
- ...

## Alternativas consideradas
### A. <nombre>
Pros / contras / **motivo de descarte**.

## Consecuencias
Positivas · Negativas · Compromisos aceptados.

## Cómo se hace cumplir
Regla R-0NN, test de arquitectura <Nombre>, puerta G-0N, revisión.

## Validación y criterios de aceptación
- [ ] ...

## Preguntas abiertas
- Q-001: ... (bloqueante: sí/no; antes de: <slice>)

## Enmiendas
### Amendment (YYYY-MM-DD) — <resumen>
Qué cambia, por qué y qué sustituye.
```

---

## Checklist de implementación

- [ ] `Directory.Build.props` con `net10.0`, `Nullable`, `TreatWarningsAsErrors`, CPM y NuGet Audit.
- [ ] `Directory.Packages.props` con *transitive pinning* y un comentario en cada versión fijada.
- [ ] Solución con `Acme.Api`, `Acme.ServiceDefaults`, `Acme.Shared.Contracts`, `Acme.Shared.Application(.Behaviors)`, `Acme.Shared.Api`, `Acme.Shared.Persistence(.EntityFramework/.Dapper)`.
- [ ] `Acme.Shared.Contracts` sin paquetes ni tipos HTTP.
- [ ] `IModule` en `Shared.Api`; cada módulo en un `.csproj` con `Domain/Application/Infrastructure/Api` y namespace = carpeta.
- [ ] Lista de módulos en `AcmeModules.All` (una línea por módulo); registro completo en `AddAcmeApi` y pipeline con `AddAcmePipeline` llamado una sola vez.
- [ ] Puertos entre módulos en `Shared.Contracts/Ports/<Dueño>/`; ningún módulo referencia a otro.
- [ ] Mapa de propiedad de tablas creado y una fila por cada tabla nueva.
- [ ] Versionado por URL con `.AddOpenApi()` del paquete `Asp.Versioning.OpenApi`.
- [ ] Un documento OpenAPI por módulo más `operational`, todo bajo `OpenApi:Enabled`.
- [ ] Cada endpoint: `MapToApiVersion`, `WithName`, `ProducesResult*`, `RequireAuthorization(...)` o `AllowAnonymous()`.
- [ ] Endpoints solo con "extraer → `SendAsync` → `ToHttpResult()`".
- [ ] `ProblemTypes` como única fuente de `type`; `CustomizeProblemDetails` añade `correlationId`, `traceId`, `instance` y normaliza `type`.
- [ ] `UseExceptionHandler()` y `UseStatusCodePages()`; `ValidationExceptionHandler` y `PermissionDeniedExceptionHandler` antes de `UnhandledExceptionTelemetryHandler`.
- [ ] `CorrelationIdMiddleware` antes de `RequestContextMiddleware`; cabecera devuelta en todas las respuestas.
- [ ] Puertos `IAppLogger<T>`/`ITracer`/`IMetrics`; `AppLogger` con estado `IReadOnlyList<KeyValuePair>`.
- [ ] `ObservabilityPipelineBehavior` (código en `02` §8) registra la categoría del resultado: un `Result` fallido no es éxito.
- [ ] `Observability:Sinks` validado con `ValidateOnStart`; secretos solo como referencias.
- [ ] `ServiceDefaults` sin exportadores; los añade `AddAcmeObservability`.
- [ ] `/health/live`, `/health/ready` y `/health` anónimos.
- [ ] `StartupConfigurationValidator.Validate` como primera línea de cada host.
- [ ] Sin `Database.Migrate()` en el arranque; drift check en CI; bundle o script por entorno.
- [ ] AppHost con `acme-api` y `acme-worker` (si hay Nivel 3).
- [ ] Tests de arquitectura de capas e independencia (ver `06`).
- [ ] ADRs en `docs/adr/` con la plantilla; decision log para patrones pequeños.

## Errores a evitar

- **ProblemDetails sin `correlationId`:** escribir objetos anónimos desde los manejadores de excepciones deja el
  cuerpo sin correlación ni `traceId`. Escribe siempre mediante `IProblemDetailsService` con un único `CustomizeProblemDetails`.
- **Un `Result` fallido contado como éxito:** si el behavior de observabilidad solo trata las excepciones como error,
  un 404 o 409 aparece como `outcome=success`. Clasifica la respuesta por `Error.Type`.
- **`type` en línea o enlaces RFC del framework:** los 401, 403 y 404 vacíos o los `type` por defecto rompen la
  discriminación del cliente. Normaliza en `CustomizeProblemDetails` y activa `UseStatusCodePages`.
- **Falta `Asp.Versioning.OpenApi` / `.AddOpenApi()`:** los endpoints versionados funcionan pero no aparecen en ningún
  documento OpenAPI.
- **Puertos de capacidad dentro del módulo dueño:** si `IFileStore` vive en `Modules/FileStorage/Application`, ningún
  otro módulo puede usarlo sin referenciar el proyecto. Muévelo a `Shared.Contracts` cuando haya un segundo consumidor.
- **Namespace distinto de la carpeta:** los tests de capas siguen pasando por prefijo, pero la telemetría por módulo o
  slice y la navegación se rompen. Mantén namespace = carpeta.
- **`IUnitOfWork` que expone `IQueryable`:** viola R-004 desde un puerto compartido (ver `03`).
- **Un manejador de excepciones singleton que inyecta servicios scoped:** `IExceptionHandler` es singleton. Lee lo que
  dependa de la petición desde `HttpContext` (`Items`, `RequestServices`).
- **`AppLogger` con un estado que solo sobrescribe `ToString()`:** el exportador OTel de logs pierde todos los atributos
  estructurados sin avisar.
- **Fallback silencioso de exportadores:** una lista de sinks vacía que "no exporta nada" oculta instrumentación muerta.
  Rechaza la configuración al arrancar.
- **Exportadores añadidos dos veces:** si `ServiceDefaults` y la extensión de observabilidad añaden OTLP, se duplican
  spans. Usar el paquete *distro* de Azure Monitor `.AspNetCore` vuelve a añadir instrumentación con el mismo resultado.
  Usa el exportador puro.
- **Captura automática del SDK de errores activada:** genera incidencias duplicadas e incluye fallos esperados. Desactívala
  y captura solo desde `INativeErrorReporter`.
- **OTLP HttpProtobuf con endpoint programático:** el SDK no añade `/v1/traces` ni las demás rutas por señal. Constrúyelas a mano.
- **`MapInboundClaims` por defecto:** renombra `scp` y otros claims a URIs heredadas y las políticas por scope devuelven
  403 siempre. Ponlo a `false` (ver `02`).
- **Ajustar opciones JWT con `Configure` cuando la librería del proveedor usa `PostConfigure`:** tu ajuste se pisa sin
  avisar. Usa `PostConfigure`.
- **Un `ICurrentUserContext` vacío por defecto:** si se pide en un endpoint sin política de permisos, debe lanzar una
  excepción en lugar de devolver un usuario "vacío" que parezca real.
- **Correlación parseada dos veces:** si el middleware de request context vuelve a leer la cabecera o genera otro id,
  las dos fuentes pueden divergir. Reutiliza `HttpContext.Items`.
- **Paquetes transitivos vulnerables con `TreatWarningsAsErrors`:** el build se rompe de repente. Fija el paquete
  parcheado en CPM con un comentario.
- **Migrar en el arranque "solo esta vez":** con varias instancias se producen carreras y cambios sin revisar. Usa
  siempre el pipeline.
- **Mezclar tags de alta cardinalidad** (ids, GUIDs, usuario) en métricas: dispara el coste y la cardinalidad del backend.
