# 03 · Persistencia y Unit of Work

Cómo se accede a datos en esta arquitectura: puertos sin EF Core para Application, implementación EF Core con varios `DbContext` por módulo, una unidad de trabajo que **no** guarda por su cuenta, auditoría y borrado lógico con interceptores, un único escritor por tabla comprobado por código, migraciones con un contexto de diseño central y la política EF vs SQL a mano (Dapper).

Léelo cuando vayas a crear el primer `DbContext` de un módulo, añadir un repositorio o una consulta, decidir entre EF y SQL, tocar auditoría/soft delete o preparar migraciones (también sobre una base de datos que ya existe).

## Contenido

1. [Visión general y niveles de adopción](#1-visión-general-y-niveles-de-adopción)
2. [Los tres proyectos de persistencia y por qué](#2-los-tres-proyectos-de-persistencia-y-por-qué)
3. [Puertos (proyecto sin EF)](#3-puertos-proyecto-sin-ef)
4. [Repositorio EF y specifications](#4-repositorio-ef-y-specifications)
5. [Unit of Work corregido](#5-unit-of-work-corregido)
6. [Cómo guarda el pipeline: coordinador de unidades de trabajo](#6-cómo-guarda-el-pipeline-coordinador-de-unidades-de-trabajo)
7. [Registro multi-contexto: `AddEfPersistence<TContext>`](#7-registro-multi-contexto-addefpersistencetcontext)
8. [Un escritor por tabla (R-002) comprobado por código](#8-un-escritor-por-tabla-r-002-comprobado-por-código)
9. [Contextos de solo lectura](#9-contextos-de-solo-lectura)
10. [Registro de `DbContext`: reintentos, interceptores, conexión](#10-registro-de-dbcontext-reintentos-interceptores-conexión)
11. [Auditoría y borrado lógico](#11-auditoría-y-borrado-lógico)
12. [SQL a mano: executors Dapper](#12-sql-a-mano-executors-dapper)
13. [Política EF vs Dapper y reglas de consultas (ADR-0013)](#13-política-ef-vs-dapper-y-reglas-de-consultas-adr-0013)
14. [Migraciones](#14-migraciones)
15. [Plantilla: mapa de propiedad de tablas](#15-plantilla-mapa-de-propiedad-de-tablas)
16. [Checklist de implementación](#checklist-de-implementación)
17. [Errores a evitar](#errores-a-evitar)

---

## 1. Visión general y niveles de adopción

| Pieza | Nivel | Regla / ADR |
|---|---|---|
| Puertos `IReadRepository<T>`, `IRepository<T>`, `IUnitOfWork` sin EF | **Nivel 1 – Base** | R-003, R-004, ADR-0003 |
| Specifications (Ardalis.Specification) | **Nivel 1 – Base** | ADR-0013 |
| Repos que **no guardan**; guarda el pipeline | **Nivel 1 – Base** | ADR-0003 §9, ADR-0005 |
| `EnableRetryOnFailure` en todo contexto | **Nivel 1 – Base** | — |
| Auditoría + soft delete con interceptores | **Nivel 1 – Base** | R-022 |
| Executors SQL (Dapper detrás de un puerto) | **Nivel 1 – Base** | R-005 |
| Migraciones controladas, sin auto-migrate en producción | **Nivel 1 – Base** | R-010, G-09 |
| Un `DbContext` por módulo, registro con claves | **Nivel 2 – Módulos** | ADR-0003 |
| Un escritor por tabla con validador y guardas | **Nivel 2 – Módulos** | R-002, G-02 |
| Contextos de solo lectura para tablas ajenas | **Nivel 2 – Módulos** | R-002 |
| Contexto de diseño central para migraciones | **Nivel 2 – Módulos** | ADR-0003 |
| Tablas `InsertOnly` compartidas (outbox) | **Nivel 3 – Avanzado** | R-012, ver `04-outbox-e-idempotencia.md` |
| Transacción compartida entre contextos | **Nivel 3 – Avanzado** (excepción) | — |

Reglas que gobiernan este fichero (explicadas en detalle en `01-arquitectura-y-modulos.md`):

- **R-001** — Una sola base de datos física. *Por qué:* las FK entre dominios existen y no se pueden romper; transacciones entre bases son lentas y frágiles.
- **R-002** — Un escritor por tabla. Cada tabla tiene **un** módulo dueño; el resto solo lee con proyecciones de lectura. *Por qué:* sin esto cualquier módulo puede corromper datos de otro y nadie lo detecta. *Cómo:* validador de modelo + interceptor de guarda + test de arquitectura (§8).
- **R-003** — Los handlers no dependen de `DbContext`. *Por qué:* Application testeable con fakes y libre de EF. *Cómo:* test de capas (ver `06-testing-y-reglas-de-arquitectura.md`).
- **R-004** — `IQueryable` no sale de Infrastructure. Es un mecanismo de composición, no un contrato. *Cómo:* test de firmas + revisión.
- **R-005** — SQL a mano solo por `ISqlQueryExecutor<TContext>` / `ISqlCommandExecutor<TContext>`; ningún módulo referencia Dapper. *Cómo:* test de referencias de ensamblado.
- **R-010** — Nunca se aplican migraciones al arrancar en producción. *Cómo:* nadie llama a `Migrate()`; el pipeline de despliegue aplica un script.
- **R-014** — Migración de consultas por riesgo: cada consulta se inventaría y se le asigna un camino (§13).
- **R-022** — Si un módulo es dueño de una tabla con columnas de auditoría o `IsDeleted`, su entidad implementa `IAuditable`/`ISoftDeletable` y su contexto registra los interceptores y el filtro (§11).

---

## 2. Los tres proyectos de persistencia y por qué

```
src/Shared/
  Acme.Shared.Contracts/Persistence/        IAuditable, ISoftDeletable, IAuditUserProvider   (sin EF)
  Acme.Shared.Persistence/                  PUERTOS. Solo Ardalis.Specification (sin EF Core)
    IReadRepository.cs  IRepository.cs  IUnitOfWork.cs  IUnitOfWorkCoordinator.cs
    ITransactionInterceptor.cs  Executors/ISqlExecutors.cs
  Acme.Shared.Persistence.EntityFramework/  IMPLEMENTACIÓN EF Core
    EfRepository.cs  EfUnitOfWork.cs  EfUnitOfWorkCoordinator.cs
    EfPersistenceServiceCollectionExtensions.cs  DbContextRegistrationExtensions.cs
    Ownership/ (TableAccess, TableAccessGuardInterceptor, TableOwnershipValidator)
    ReadOnly/  (ReadOnlyDbContext, ReadOnlyCommandInterceptor)
    Auditing/  (AuditAndSoftDeleteInterceptor, SoftDeleteModelBuilderExtensions)
    Outbox/ Idempotency/                    → ver 04-outbox-e-idempotencia.md
  Acme.Shared.Persistence.Dapper/           Implementación de los executors (Dapper PrivateAssets="all")
src/Persistence/
  Acme.Persistence.Migrations/              Contexto de diseño central + Migrations/  (nunca en runtime)
```

**Por qué tres y no uno:**

| Proyecto | Lo referencia | Motivo |
|---|---|---|
| `Acme.Shared.Persistence` (puertos) | Application de los módulos | Application compila sin EF Core. Ardalis.Specification **sin** `.EntityFrameworkCore` no arrastra EF. |
| `Acme.Shared.Persistence.EntityFramework` | Carpeta Infrastructure de los módulos (que define su `DbContext`) y los hosts | Repositorio genérico, UoW, interceptores y registro escritos una sola vez. |
| `Acme.Shared.Persistence.Dapper` | **Solo los hosts** (`Acme.Api`, `Acme.WorkerHost`) | Dapper es un detalle de adaptador. Si mañana se cambia por ADO.NET, ningún módulo se entera. `PrivateAssets="all"` impide que el paquete fluya a quien referencie el proyecto. |

Alternativas descartadas: un único proyecto `Persistence` con EF dentro (Application acaba viendo `DbContext`); repos con `IQueryable` en la interfaz (EF se filtra a todos los consumidores).

> Los módulos son **un proyecto cada uno** con carpetas `Domain/Application/Infrastructure/Api` (R-019). Por eso el proyecto del módulo referencia EF Core: lo usa su carpeta Infrastructure. Lo que mantiene Application limpia es el test de capas de `06-testing-y-reglas-de-arquitectura.md`, que debe comprobar también los **cuerpos** de los métodos (IL), no solo las firmas.

`Acme.Shared.Persistence.csproj`:

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <!-- Data-access PORTS only (R-003/R-004/R-005). No EF Core here. -->
  <ItemGroup>
    <PackageReference Include="Ardalis.Specification" />
  </ItemGroup>
  <ItemGroup>
    <ProjectReference Include="..\Acme.Shared.Contracts\Acme.Shared.Contracts.csproj" />
  </ItemGroup>
</Project>
```

`Acme.Shared.Persistence.Dapper.csproj`:

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <!-- Dapper-backed raw-SQL executors. Referenced ONLY by hosts (R-005). -->
  <ItemGroup>
    <!-- PrivateAssets="all": Dapper must not flow transitively to any consumer. -->
    <PackageReference Include="Dapper" PrivateAssets="all" />
    <PackageReference Include="Microsoft.EntityFrameworkCore.Relational" />
  </ItemGroup>
  <ItemGroup>
    <ProjectReference Include="..\Acme.Shared.Persistence\Acme.Shared.Persistence.csproj" />
  </ItemGroup>
</Project>
```

---

## 3. Puertos (proyecto sin EF)

**Nivel 1 – Base.**

### 3.1 `IReadRepository<T>` e `IRepository<T>`

No heredamos de `IReadRepositoryBase<T>` de Ardalis porque trae `ListAsync()` sin specification (un `GetAll` sin límites, anti-patrón de ADR-0003) y de `IRepositoryBase<T>` porque sus `AddAsync/UpdateAsync/DeleteAsync` **llaman a `SaveChangesAsync`**. Definimos un puerto más estrecho que sigue usando las specifications de Ardalis.

```csharp
using Ardalis.Specification;

namespace Acme.Shared.Persistence;

/// <summary>
/// Read port over specifications (R-003/R-004). Returns materialized results, never IQueryable.
/// Implementations read WITHOUT change tracking.
/// </summary>
public interface IReadRepository<T> where T : class
{
    /// <summary>Single-column primary key lookup. For composite keys use a specification.</summary>
    Task<T?> GetByIdAsync<TId>(TId id, CancellationToken ct = default) where TId : notnull;

    Task<T?> FirstOrDefaultAsync(ISpecification<T> specification, CancellationToken ct = default);

    Task<TResult?> FirstOrDefaultAsync<TResult>(ISpecification<T, TResult> specification, CancellationToken ct = default);

    Task<T?> SingleOrDefaultAsync(ISingleResultSpecification<T> specification, CancellationToken ct = default);

    Task<TResult?> SingleOrDefaultAsync<TResult>(
        ISingleResultSpecification<T, TResult> specification, CancellationToken ct = default);

    Task<IReadOnlyList<T>> ListAsync(ISpecification<T> specification, CancellationToken ct = default);

    Task<IReadOnlyList<TResult>> ListAsync<TResult>(ISpecification<T, TResult> specification, CancellationToken ct = default);

    /// <summary>Counts ignoring paging (Skip/Take) of the specification.</summary>
    Task<int> CountAsync(ISpecification<T> specification, CancellationToken ct = default);

    Task<bool> AnyAsync(ISpecification<T> specification, CancellationToken ct = default);
}

/// <summary>
/// Read/write port for aggregates the module OWNS (R-002). Reads are TRACKED (load to modify).
/// Write methods only touch the change tracker: SaveChanges is never called here; the pipeline commits.
/// </summary>
public interface IRepository<T> : IReadRepository<T> where T : class
{
    void Add(T entity);
    void AddRange(IEnumerable<T> entities);

    /// <summary>Only for DETACHED entities. Entities loaded through this repository are tracked:
    /// just change them, do not call Update (it marks the whole graph as modified).</summary>
    void Update(T entity);

    void Remove(T entity);
    void RemoveRange(IEnumerable<T> entities);
}
```

Semántica explícita: **`IReadRepository<T>` lee sin tracking; `IRepository<T>` lee con tracking.** Un handler de consulta pide `IReadRepository<T>`; un handler de comando que va a modificar pide `IRepository<T>`.

### 3.2 `IUnitOfWork` — sin `IQueryable`, sin `DbSet`, sin `IDisposable`

```csharp
namespace Acme.Shared.Persistence;

/// <summary>
/// One unit of work per writable DbContext per scope. EF-free on purpose (R-003/R-004).
/// Normal command flow never calls it: the pipeline commits through <see cref="IUnitOfWorkCoordinator"/>.
/// Explicit use is for workers and background jobs (see 04-outbox-e-idempotencia.md).
/// </summary>
public interface IUnitOfWork
{
    /// <summary>Logical name (the context type name), for logs and errors.</summary>
    string Name { get; }

    /// <summary>True when there are added, modified or deleted entities not yet written.</summary>
    bool HasPendingChanges { get; }

    bool HasActiveTransaction { get; }

    /// <summary>Writes pending changes. Inside a transaction it does NOT commit; only the transaction does.</summary>
    Task<int> SaveChangesAsync(CancellationToken ct = default);

    /// <summary>
    /// Runs <paramref name="operation"/> in a database transaction with transient-fault retries.
    /// If a transaction is already active it joins it. If <paramref name="shouldCommit"/> returns false
    /// the work is rolled back and the result is still returned (no exception for business failures).
    /// The operation must load everything it modifies INSIDE the delegate: tracked state is cleared on retry.
    /// </summary>
    Task<TResult> ExecuteInTransactionAsync<TResult>(
        Func<CancellationToken, Task<TResult>> operation,
        Func<TResult, bool>? shouldCommit = null,
        CancellationToken ct = default);

    /// <summary>Drops every tracked entity (ChangeTracker.Clear). Used after a failed command.</summary>
    void DiscardChanges();
}
```

> Nombre: `SaveChangesAsync`, no `CommitAsync`. Dentro de una transacción no confirma nada y el nombre no debe mentir. Si en otro fichero de la skill ves `unitOfWork.CommitAsync(ct)`, es la misma operación: usa `SaveChangesAsync`.

### 3.3 `IUnitOfWorkCoordinator` — lo que usa el `TransactionBehavior`

```csharp
namespace Acme.Shared.Persistence;

/// <summary>
/// Commit point for the dispatcher pipeline (ADR-0005). Knows every writable unit of work in the scope.
/// </summary>
public interface IUnitOfWorkCoordinator
{
    /// <summary>Marks the start of a command. Throws if a command is already running in this scope
    /// (a handler must not dispatch another command; use an orchestrator, see 07-orchestrators.md).</summary>
    IDisposable BeginCommand(string commandName);

    bool HasPendingChanges { get; }

    /// <summary>Saves the contexts that have changes. More than one dirty writable context is an error
    /// unless they share a connection (then a single shared transaction is used).</summary>
    Task<int> CommitAsync(CancellationToken ct = default);

    /// <summary>Discards tracked changes in every writable context (failed Result or exception).</summary>
    void DiscardAll();
}
```

### 3.4 `ITransactionInterceptor` — observador de transacciones explícitas

```csharp
namespace Acme.Shared.Persistence;

/// <summary>Observer for explicit transactions (logging, metrics). Its failures never affect business code.</summary>
public interface ITransactionInterceptor
{
    Task OnStartedAsync(Guid transactionId, string unitOfWork, int attempt, CancellationToken ct);
    Task OnCommittedAsync(Guid transactionId, string unitOfWork, CancellationToken ct);
    Task OnRolledBackAsync(Guid transactionId, string unitOfWork, Exception? error, CancellationToken ct);
}
```

### 3.5 Puertos de SQL a mano

`TContext` es un tipo "etiqueta": no hay restricción `where TContext : DbContext`, así el proyecto de puertos sigue sin EF. La implementación (§12) sí lo restringe.

```csharp
namespace Acme.Shared.Persistence.Executors;

/// <summary>Raw read SQL bound to the connection of <typeparamref name="TContext"/> (R-005).
/// SQL MUST be parameterized: @Name placeholders, never string concatenation.</summary>
public interface ISqlQueryExecutor<TContext>
{
    Task<IReadOnlyList<T>> QueryAsync<T>(string sql, object? parameters = null, CancellationToken ct = default);

    /// <summary>First row or default. Never throws for several rows.</summary>
    Task<T?> QueryFirstOrDefaultAsync<T>(string sql, object? parameters = null, CancellationToken ct = default);

    /// <summary>Single row or default. THROWS if more than one row is returned.</summary>
    Task<T?> QuerySingleOrDefaultAsync<T>(string sql, object? parameters = null, CancellationToken ct = default);
}

/// <summary>Raw command SQL. Only the module that OWNS the table may use it (R-002), and only for bulk work.
/// Bypasses EF interceptors: no audit stamping, no soft delete, no query filters.</summary>
public interface ISqlCommandExecutor<TContext>
{
    Task<int> ExecuteAsync(string sql, object? parameters = null, CancellationToken ct = default);
}
```

### 3.6 Marcadores de auditoría (en `Acme.Shared.Contracts`, sin EF)

```csharp
namespace Acme.Shared.Contracts.Persistence;

/// <summary>Entity with audit columns stamped automatically on save. Never set them by hand.</summary>
public interface IAuditable
{
    DateTime CreatedAtUtc { get; set; }
    string CreatedBy { get; set; }
    DateTime? ModifiedAtUtc { get; set; }
    string? ModifiedBy { get; set; }
}

/// <summary>Entity deleted logically: Remove() becomes UPDATE IsDeleted = 1. Excluded from reads by default.</summary>
public interface ISoftDeletable
{
    bool IsDeleted { get; set; }
}

/// <summary>Who is writing. API: the authenticated user. Worker/background: a system identity.</summary>
public interface IAuditUserProvider
{
    string GetAuditUser();
}
```

> Base de datos heredada con otras columnas de auditoría (por ejemplo solo "último cambio"): mantén los nombres de la interfaz en la entidad y mapea con `HasColumnName("LastChangeUser")`. Si las columnas no existen, define una interfaz reducida (`ILastModifiedAuditable`) y adapta el interceptor; no inventes columnas.

---

## 4. Repositorio EF y specifications

**Nivel 1 – Base.**

### 4.1 `EfRepository<T>`

Una clase para los dos puertos; el constructor decide si lee con tracking.

```csharp
using System.Linq.Expressions;
using Acme.Shared.Persistence;
using Ardalis.Specification;
using Ardalis.Specification.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore;

namespace Acme.Shared.Persistence.EntityFramework;

/// <summary>EF implementation of IReadRepository/IRepository. Never calls SaveChanges.</summary>
internal sealed class EfRepository<T>(DbContext context, bool tracking) : IRepository<T>
    where T : class
{
    private readonly ISpecificationEvaluator _evaluator = SpecificationEvaluator.Default;

    private IQueryable<T> Source => tracking ? context.Set<T>() : context.Set<T>().AsNoTracking();

    public async Task<T?> GetByIdAsync<TId>(TId id, CancellationToken ct = default) where TId : notnull
        => tracking
            ? await context.Set<T>().FindAsync([id], ct)
            : await Source.FirstOrDefaultAsync(KeyEquals(id), ct);

    public Task<T?> FirstOrDefaultAsync(ISpecification<T> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification).FirstOrDefaultAsync(ct);

    public Task<TResult?> FirstOrDefaultAsync<TResult>(ISpecification<T, TResult> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification).FirstOrDefaultAsync(ct);

    public Task<T?> SingleOrDefaultAsync(ISingleResultSpecification<T> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification).SingleOrDefaultAsync(ct);

    public Task<TResult?> SingleOrDefaultAsync<TResult>(
        ISingleResultSpecification<T, TResult> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification).SingleOrDefaultAsync(ct);

    public async Task<IReadOnlyList<T>> ListAsync(ISpecification<T> specification, CancellationToken ct = default)
        => await _evaluator.GetQuery(Source, specification).ToListAsync(ct);

    public async Task<IReadOnlyList<TResult>> ListAsync<TResult>(
        ISpecification<T, TResult> specification, CancellationToken ct = default)
        => await _evaluator.GetQuery(Source, specification).ToListAsync(ct);

    // evaluateCriteriaOnly: ignore Skip/Take/OrderBy so the count is the TOTAL, not the page size.
    public Task<int> CountAsync(ISpecification<T> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification, evaluateCriteriaOnly: true).CountAsync(ct);

    public Task<bool> AnyAsync(ISpecification<T> specification, CancellationToken ct = default)
        => _evaluator.GetQuery(Source, specification, evaluateCriteriaOnly: true).AnyAsync(ct);

    public void Add(T entity) => context.Set<T>().Add(entity);
    public void AddRange(IEnumerable<T> entities) => context.Set<T>().AddRange(entities);
    public void Update(T entity) => context.Set<T>().Update(entity);
    public void Remove(T entity) => context.Set<T>().Remove(entity);
    public void RemoveRange(IEnumerable<T> entities) => context.Set<T>().RemoveRange(entities);

    // Builds e => EF.Property<TId>(e, "<Key>") == id, with id captured as a SQL parameter.
    private Expression<Func<T, bool>> KeyEquals<TId>(TId id)
    {
        var key = context.Model.FindEntityType(typeof(T))?.FindPrimaryKey()
            ?? throw new InvalidOperationException($"{typeof(T).Name} has no primary key.");
        if (key.Properties.Count != 1)
            throw new NotSupportedException($"{typeof(T).Name} has a composite key; use a specification.");

        var entity = Expression.Parameter(typeof(T), "e");
        var property = Expression.Call(
            typeof(EF), nameof(EF.Property), [typeof(TId)], entity, Expression.Constant(key.Properties[0].Name));
        Expression<Func<TId>> captured = () => id; // closure => parameterized, not a literal
        return Expression.Lambda<Func<T, bool>>(Expression.Equal(property, captured.Body), entity);
    }
}
```

### 4.2 Specifications (Ardalis.Specification)

Reglas (ADR-0013, Apéndice D): nombre `{IntenciónDeNegocio}Spec`, una sola intención por spec, sin mapeo fuera de `Select`, sin autorización, sin efectos ni llamadas a servicios. Si pasa de ~15 líneas o tiene ramas para formas distintas, se parte.

```csharp
using Acme.Modules.Orders.Domain;
using Ardalis.Specification;

namespace Acme.Modules.Orders.Application.Queries.GetCustomerOrders;

/// <summary>Paged active (Draft/Pending) orders of a customer, projected to a DTO in SQL.</summary>
public sealed class OpenOrdersByCustomerSpec : Specification<Order, OrderSummaryDto>
{
    public OpenOrdersByCustomerSpec(string customerId, int page, int pageSize)
    {
        Query.Where(o => o.CustomerId == customerId
                      && (o.Status == OrderStatus.Draft || o.Status == OrderStatus.Pending))
             .OrderByDescending(o => o.CreatedAtUtc)
             .ThenBy(o => o.Id)                       // stable order before paging
             .Skip((page - 1) * pageSize)
             .Take(pageSize);

        Query.Select(o => new OrderSummaryDto(o.Id, o.Number, o.CreatedAtUtc, o.Lines.Count, o.Lines.Sum(l => l.Quantity * l.UnitPrice)));
    }
}

/// <summary>Order with its lines, to be modified (used with IRepository: tracked).</summary>
public sealed class OrderWithLinesSpec : Specification<Order>, ISingleResultSpecification<Order>
{
    public OrderWithLinesSpec(Guid orderId) =>
        Query.Where(o => o.Id == orderId).Include(o => o.Lines);
}
```

Handler de consulta (no ve EF, devuelve DTO materializado):

```csharp
public sealed class GetCustomerOrdersHandler(IReadRepository<Order> orders)
    : IQueryHandler<GetCustomerOrdersQuery, Result<PagedResult<OrderSummaryDto>>>
{
    public async Task<Result<PagedResult<OrderSummaryDto>>> HandleAsync(GetCustomerOrdersQuery query, CancellationToken ct)
    {
        var spec = new OpenOrdersByCustomerSpec(query.CustomerId, query.Page, query.PageSize);
        var items = await orders.ListAsync(spec, ct);
        var total = await orders.CountAsync(spec, ct);   // total, not page size (evaluateCriteriaOnly)
        return Result.Success(new PagedResult<OrderSummaryDto>(items, total, query.Page, query.PageSize));
    }
}
```

Dónde viven las specs: en Application si expresan intención sin detalles de EF (como las de arriba); en Infrastructure (detrás de un puerto de consulta) si dependen de comportamiento EF (`AsSplitQuery`, `IgnoreQueryFilters`, hints). Elige una convención por módulo y escríbela.

### 4.3 Puertos de consulta con intención (para lecturas que no son "una entidad por criterio")

```csharp
// Application/Ports — named by business intent, returns materialized DTOs
public interface IOrderReportQueries
{
    Task<IReadOnlyList<CustomerSalesRow>> GetMonthlySalesByCustomerAsync(int year, int month, CancellationToken ct);
}

// Infrastructure/Queries — free to use EF, IQueryable composition or the SQL executor
internal sealed class OrderReportQueries(OrdersDbContext db) : IOrderReportQueries
{
    public async Task<IReadOnlyList<CustomerSalesRow>> GetMonthlySalesByCustomerAsync(int year, int month, CancellationToken ct)
    {
        var from = new DateTime(year, month, 1, 0, 0, 0, DateTimeKind.Utc);
        var to = from.AddMonths(1);

        return await db.Orders
            .AsNoTracking()
            .TagWith(nameof(GetMonthlySalesByCustomerAsync))   // traceable in SQL profiler / APM
            .Where(o => o.CreatedAtUtc >= from && o.CreatedAtUtc < to)
            .GroupBy(o => o.CustomerId)                          // grouping in SQL, not in memory
            .Select(g => new CustomerSalesRow(g.Key, g.Count(), g.SelectMany(o => o.Lines).Sum(l => l.Quantity * l.UnitPrice)))
            .ToListAsync(ct);
    }
}
```

---

## 5. Unit of Work corregido

**Nivel 1 – Base.** Un `EfUnitOfWork<TContext>` por contexto escribible y por scope. No implementa `IDisposable`: el `DbContext` es del contenedor de DI.

```csharp
using Acme.Shared.Persistence;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage;

namespace Acme.Shared.Persistence.EntityFramework;

/// <summary>Gives the coordinator access to the context without exposing EF on the public port.</summary>
internal interface IEfUnitOfWork : IUnitOfWork
{
    DbContext Context { get; }
}

public sealed class EfUnitOfWork<TContext>(
    TContext context,
    IEnumerable<ITransactionInterceptor> interceptors) : IEfUnitOfWork
    where TContext : DbContext
{
    private readonly ITransactionInterceptor[] _interceptors = interceptors.ToArray();

    DbContext IEfUnitOfWork.Context => context;

    public string Name => typeof(TContext).Name;

    public bool HasPendingChanges => context.ChangeTracker.HasChanges();

    // Truth comes from EF, not from a private field: also sees transactions opened elsewhere.
    public bool HasActiveTransaction => context.Database.CurrentTransaction is not null;

    public Task<int> SaveChangesAsync(CancellationToken ct = default) => context.SaveChangesAsync(ct);

    public void DiscardChanges() => context.ChangeTracker.Clear();

    public async Task<TResult> ExecuteInTransactionAsync<TResult>(
        Func<CancellationToken, Task<TResult>> operation,
        Func<TResult, bool>? shouldCommit = null,
        CancellationToken ct = default)
    {
        // Nested call: the outer transaction owns commit and retries. Flush the outer work first so that a
        // failing inner operation can discard only its own changes.
        if (HasActiveTransaction)
        {
            await context.SaveChangesAsync(ct);
            var inner = await operation(ct);
            if (shouldCommit?.Invoke(inner) ?? true)
                await context.SaveChangesAsync(ct);
            else
                DiscardUnsavedChanges();
            return inner;
        }

        var strategy = context.Database.CreateExecutionStrategy();
        var attempt = 0;

        return await strategy.ExecuteAsync(async () =>
        {
            attempt++;
            // On retry, drop what the failed attempt left in the tracker (avoids double Adds).
            if (attempt > 1) context.ChangeTracker.Clear();

            var transactionId = Guid.NewGuid();
            await using var tx = await context.Database.BeginTransactionAsync(ct);
            await NotifyAsync(i => i.OnStartedAsync(transactionId, Name, attempt, ct));

            try
            {
                var result = await operation(ct);

                if (!(shouldCommit?.Invoke(result) ?? true))
                {
                    await tx.RollbackAsync(CancellationToken.None);
                    context.ChangeTracker.Clear();
                    await NotifyAsync(i => i.OnRolledBackAsync(transactionId, Name, null, CancellationToken.None));
                    return result; // business failure: no exception
                }

                await context.SaveChangesAsync(ct);
                await tx.CommitAsync(ct);
                await NotifyAsync(i => i.OnCommittedAsync(transactionId, Name, CancellationToken.None));
                return result;
            }
            catch (Exception ex)
            {
                // Rollback must never hide the original exception (and must not use a cancelled token).
                try { await tx.RollbackAsync(CancellationToken.None); } catch { /* connection may be broken */ }
                context.ChangeTracker.Clear();
                await NotifyAsync(i => i.OnRolledBackAsync(transactionId, Name, ex, CancellationToken.None));
                throw; // the execution strategy decides whether to retry
            }
        });
    }

    // Undo unsaved changes, keep already-saved entities tracked (used by the nested path).
    private void DiscardUnsavedChanges()
    {
        foreach (var entry in context.ChangeTracker.Entries().ToList())
        {
            switch (entry.State)
            {
                case EntityState.Added:
                    entry.State = EntityState.Detached;
                    break;
                case EntityState.Modified:
                case EntityState.Deleted:
                    entry.CurrentValues.SetValues(entry.OriginalValues);
                    entry.State = EntityState.Unchanged;
                    break;
            }
        }
    }

    // Observers: their failure must never break the business operation.
    private async Task NotifyAsync(Func<ITransactionInterceptor, Task> call)
    {
        foreach (var interceptor in _interceptors)
        {
            try { await call(interceptor); }
            catch { /* swallow: observer only */ }
        }
    }
}
```

Interceptor de ejemplo:

```csharp
public sealed class LoggingTransactionInterceptor(ILogger<LoggingTransactionInterceptor> logger) : ITransactionInterceptor
{
    public Task OnStartedAsync(Guid id, string uow, int attempt, CancellationToken ct)
    {
        logger.LogInformation("Transaction {TransactionId} on {UnitOfWork} started (attempt {Attempt})", id, uow, attempt);
        return Task.CompletedTask;
    }

    public Task OnCommittedAsync(Guid id, string uow, CancellationToken ct)
    {
        logger.LogInformation("Transaction {TransactionId} on {UnitOfWork} committed", id, uow);
        return Task.CompletedTask;
    }

    public Task OnRolledBackAsync(Guid id, string uow, Exception? error, CancellationToken ct)
    {
        if (error is null) logger.LogInformation("Transaction {TransactionId} on {UnitOfWork} rolled back (business failure)", id, uow);
        else logger.LogWarning(error, "Transaction {TransactionId} on {UnitOfWork} rolled back", id, uow);
        return Task.CompletedTask;
    }
}
```

Puntos importantes:

- **Commit desconocido.** Si la conexión cae durante `CommitAsync`, SQL Server puede haber confirmado y la estrategia reintentar igualmente. Donde un duplicado es grave: idempotencia (`04-outbox-e-idempotencia.md`) o restricción única.
- **`ChangeTracker.Clear()` al reintentar** borra también lo cargado antes de la transacción. Regla: el delegado carga dentro todo lo que modifica.
- **Cuándo usar `ExecuteInTransactionAsync`:** en workers o jobs que combinan varias operaciones que deben ser atómicas (por ejemplo `ExecuteUpdateAsync` + `SaveChangesAsync`). En el flujo normal de comandos **no** se usa: un único `SaveChangesAsync` ya es atómico (EF lo envuelve en su propia transacción y la estrategia de reintentos lo repite si falla de forma transitoria).

---

## 6. Cómo guarda el pipeline: coordinador de unidades de trabajo

**Nivel 1 – Base** (un contexto) / **Nivel 2** (varios).

El `TransactionBehavior` (versión canónica y orden del pipeline en `02-dispatcher-y-pipeline.md`) no conoce EF: delega en `IUnitOfWorkCoordinator`. Lo que hace, en este orden:

1. Las consultas pasan sin más. Si una consulta deja cambios en el tracker, se avisa en el log y se descartan (las mutaciones solo van por comandos, R-006).
2. Comando: `BeginCommand` (falla si ya hay un comando en curso en el scope: un handler no despacha otro comando).
3. Se ejecuta el handler. Si lanza → `DiscardAll()` y se relanza.
4. Si devuelve `Result` fallido → `DiscardAll()` y se devuelve el `Result` (sin excepción, sin commit).
5. Si devuelve éxito → `CommitAsync()`: guarda **solo** los contextos con cambios. Cero → nada. Uno → un `SaveChangesAsync` (atómico, incluye la fila de outbox encolada en ese contexto). Más de uno → error, salvo que compartan conexión (transacción compartida, excepción documentada).

```csharp
// Reference shape (canonical code lives in 02-dispatcher-y-pipeline.md).
public sealed class TransactionBehavior<TRequest, TResponse>(
    IUnitOfWorkCoordinator unitOfWork,
    ILogger<TransactionBehavior<TRequest, TResponse>> logger) : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    public async Task<TResponse> HandleAsync(TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        if (request is not IBaseCommand)
        {
            var queryResponse = await next(ct);
            if (unitOfWork.HasPendingChanges)
            {
                logger.LogWarning("Query {Request} left tracked changes; discarding them", typeof(TRequest).Name);
                unitOfWork.DiscardAll();
            }
            return queryResponse;
        }

        using var command = unitOfWork.BeginCommand(typeof(TRequest).Name);

        TResponse response;
        try
        {
            response = await next(ct);
        }
        catch
        {
            unitOfWork.DiscardAll();
            throw;
        }

        if (response is Result { IsSuccess: false })
        {
            unitOfWork.DiscardAll();
            return response;
        }

        await unitOfWork.CommitAsync(ct);
        return response;
    }
}
```

Implementación del coordinador:

```csharp
using Acme.Shared.Persistence;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace Acme.Shared.Persistence.EntityFramework;

public sealed class PersistenceOptions
{
    /// <summary>Allow committing several dirty writable contexts in one shared transaction.
    /// Requires those contexts to be registered with a shared connection (§10). Default: false.</summary>
    public bool AllowSharedTransaction { get; set; }
}

internal sealed class EfUnitOfWorkCoordinator(
    IEnumerable<IUnitOfWork> unitsOfWork,                 // one instance per writable context (§7)
    IEnumerable<ITransactionInterceptor> interceptors,
    IOptions<PersistenceOptions> options,
    ILogger<EfUnitOfWorkCoordinator> logger) : IUnitOfWorkCoordinator
{
    private readonly IUnitOfWork[] _units = unitsOfWork.ToArray();
    private string? _currentCommand;

    public bool HasPendingChanges => _units.Any(u => u.HasPendingChanges);

    public IDisposable BeginCommand(string commandName)
    {
        if (_currentCommand is not null)
            throw new InvalidOperationException(
                $"Command '{commandName}' was dispatched while '{_currentCommand}' is running in the same scope. " +
                "A handler must not dispatch another command: reuse logic through an orchestrator.");
        _currentCommand = commandName;
        return new CommandScope(this);
    }

    public void DiscardAll()
    {
        foreach (var unit in _units) unit.DiscardChanges();
    }

    public async Task<int> CommitAsync(CancellationToken ct = default)
    {
        var dirty = _units.Where(u => u.HasPendingChanges).ToList();
        switch (dirty.Count)
        {
            case 0:
                return 0;
            case 1:
                return await dirty[0].SaveChangesAsync(ct); // one SaveChanges = one atomic transaction
            default:
                if (!options.Value.AllowSharedTransaction)
                    throw new InvalidOperationException(
                        "More than one writable context has changes in a single command: " +
                        string.Join(", ", dirty.Select(d => d.Name)) +
                        ". Commits would not be atomic. Write through one context (R-002) or use the outbox.");
                return await SaveInSharedTransactionAsync(dirty.Cast<IEfUnitOfWork>().Select(u => u.Context).ToList(), ct);
        }
    }

    // EF documented pattern for retries with several contexts: SaveChanges(acceptAllChangesOnSuccess: false)
    // inside the execution strategy, AcceptAllChanges only after the commit succeeded.
    private async Task<int> SaveInSharedTransactionAsync(IReadOnlyList<DbContext> contexts, CancellationToken ct)
    {
        var connection = contexts[0].Database.GetDbConnection();
        if (contexts.Any(c => !ReferenceEquals(c.Database.GetDbConnection(), connection)))
            throw new InvalidOperationException("Shared transaction requires all contexts to share one DbConnection (§10).");

        var strategy = contexts[0].Database.CreateExecutionStrategy();
        var written = await strategy.ExecuteAsync(async () =>
        {
            var transactionId = Guid.NewGuid();
            await using var tx = await contexts[0].Database.BeginTransactionAsync(ct);
            await NotifyAsync(i => i.OnStartedAsync(transactionId, "shared", 1, ct));
            try
            {
                foreach (var other in contexts.Skip(1))
                    await other.Database.UseTransactionAsync(tx.GetDbTransaction(), ct);

                var total = 0;
                foreach (var context in contexts)
                    total += await context.SaveChangesAsync(acceptAllChangesOnSuccess: false, ct);

                await tx.CommitAsync(ct);
                await NotifyAsync(i => i.OnCommittedAsync(transactionId, "shared", CancellationToken.None));
                return total;
            }
            catch (Exception ex)
            {
                try { await tx.RollbackAsync(CancellationToken.None); } catch { /* ignore */ }
                await NotifyAsync(i => i.OnRolledBackAsync(transactionId, "shared", ex, CancellationToken.None));
                throw;
            }
            finally
            {
                foreach (var other in contexts.Skip(1))
                    await other.Database.UseTransactionAsync(null, CancellationToken.None);
            }
        });

        foreach (var context in contexts) context.ChangeTracker.AcceptAllChanges();
        return written;
    }

    private async Task NotifyAsync(Func<ITransactionInterceptor, Task> call)
    {
        foreach (var interceptor in interceptors)
        {
            try { await call(interceptor); }
            catch (Exception ex) { logger.LogDebug(ex, "Transaction interceptor failed"); }
        }
    }

    private sealed class CommandScope(EfUnitOfWorkCoordinator owner) : IDisposable
    {
        public void Dispose() => owner._currentCommand = null;
    }
}
```

Notas:

- **Qué contextos participan:** solo los registrados con `AddEfPersistence<TContext>()`. El contexto de idempotencia **no** participa: su reserva se confirma aparte a propósito (ver `04-outbox-e-idempotencia.md`).
- **Por qué fallar con más de un contexto sucio:** cada contexto tiene su conexión y su transacción implícita. Guardar uno detrás de otro deja el primero confirmado si el segundo falla. Lo correcto casi siempre es que el comando escriba en **un** contexto (el del módulo dueño, R-002) y que los efectos en otros módulos vayan por puerto u outbox.
- **Workers:** no pasan por el pipeline. Llaman a `IUnitOfWork.SaveChangesAsync()` (o `ExecuteInTransactionAsync`) del contexto que corresponda, resuelto por clave: `[FromKeyedServices(typeof(OrdersDbContext))] IUnitOfWork unitOfWork`.

---

## 7. Registro multi-contexto: `AddEfPersistence<TContext>`

**Nivel 2 – Módulos.**

Convención: **cada propiedad pública `DbSet<T>` del contexto es un agregado que ese contexto escribe.** Las entidades que el contexto solo mapea (proyecciones de lectura, la tabla de outbox en un contexto productor) se configuran con `ApplyConfiguration`/`Entity<T>()` **sin** `DbSet` público, así no reciben repositorio.

Lo que corrige frente a una versión ingenua:

- **Una sola instancia de UoW por contexto y scope.** La clave y la enumeración resuelven el mismo objeto.
- **Repositorios cerrados por entidad**, ligados a su contexto. Nunca un `IReadRepository<>` genérico abierto (respondería para entidades de cualquier contexto con el contexto equivocado).
- **Duplicados detectados**: la misma entidad desde dos contextos o el mismo contexto registrado dos veces lanza con un mensaje claro.

```csharp
using System.Reflection;
using Acme.Shared.Persistence;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace Acme.Shared.Persistence.EntityFramework;

public static class EfPersistenceServiceCollectionExtensions
{
    /// <summary>Registers repositories (per entity) and one unit of work for a WRITABLE context.
    /// The context itself must be registered with AddWritableDbContext (§10).</summary>
    public static IServiceCollection AddEfPersistence<TContext>(this IServiceCollection services)
        where TContext : DbContext
    {
        PersistenceRegistry.GetOrAdd(services).Register(typeof(TContext), ContextKind.Writable);

        foreach (var entity in GetAggregateRoots<TContext>())
            InvokeGeneric(nameof(RegisterRepositories), typeof(TContext), entity, services, true);

        // ONE instance per scope; keyed and unkeyed both forward to it.
        services.AddScoped<EfUnitOfWork<TContext>>();
        services.AddKeyedScoped<IUnitOfWork>(typeof(TContext), (sp, _) => sp.GetRequiredService<EfUnitOfWork<TContext>>());
        services.AddScoped<IUnitOfWork>(sp => sp.GetRequiredService<EfUnitOfWork<TContext>>());

        services.TryAddScoped<IUnitOfWorkCoordinator, EfUnitOfWorkCoordinator>();
        services.AddOptions<PersistenceOptions>();
        return services;
    }

    /// <summary>Registers read repositories only, for a READ-ONLY context (§9). No unit of work.</summary>
    public static IServiceCollection AddReadOnlyPersistence<TContext>(this IServiceCollection services)
        where TContext : ReadOnlyDbContext
    {
        PersistenceRegistry.GetOrAdd(services).Register(typeof(TContext), ContextKind.ReadOnly);

        foreach (var entity in GetAggregateRoots<TContext>())
            InvokeGeneric(nameof(RegisterRepositories), typeof(TContext), entity, services, false);

        return services;
    }

    private static void RegisterRepositories<TContext, TEntity>(IServiceCollection services, bool writable)
        where TContext : DbContext
        where TEntity : class
    {
        if (services.Any(d => d.ServiceType == typeof(IReadRepository<TEntity>)))
            throw new InvalidOperationException(
                $"'{typeof(TEntity).Name}' is exposed as DbSet by more than one context ('{typeof(TContext).Name}' is the second). " +
                "Each entity type belongs to exactly one context (R-002). Use a separate projection type for reads.");

        services.AddScoped<IReadRepository<TEntity>>(sp =>
            new EfRepository<TEntity>(sp.GetRequiredService<TContext>(), tracking: false));

        if (writable)
            services.AddScoped<IRepository<TEntity>>(sp =>
                new EfRepository<TEntity>(sp.GetRequiredService<TContext>(), tracking: true));
    }

    private static IEnumerable<Type> GetAggregateRoots<TContext>() where TContext : DbContext
        => typeof(TContext)
            .GetProperties(BindingFlags.Public | BindingFlags.Instance)
            .Where(p => p.PropertyType.IsGenericType && p.PropertyType.GetGenericTypeDefinition() == typeof(DbSet<>))
            .Select(p => p.PropertyType.GetGenericArguments()[0])
            .Distinct();

    private static void InvokeGeneric(string method, Type context, Type entity, IServiceCollection services, bool writable)
        => typeof(EfPersistenceServiceCollectionExtensions)
            .GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static)!
            .MakeGenericMethod(context, entity)
            .Invoke(null, [services, writable]);
}

public enum ContextKind { Writable, ReadOnly }

/// <summary>Context types registered in this host, used by the startup ownership check (§8).</summary>
public sealed class PersistenceRegistry
{
    private readonly Dictionary<Type, ContextKind> _contexts = [];

    public IReadOnlyDictionary<Type, ContextKind> Contexts => _contexts;

    public void Register(Type contextType, ContextKind kind)
    {
        if (!_contexts.TryAdd(contextType, kind))
            throw new InvalidOperationException($"'{contextType.Name}' is already registered for persistence.");
    }

    internal static PersistenceRegistry GetOrAdd(IServiceCollection services)
    {
        if (services.FirstOrDefault(d => d.ServiceType == typeof(PersistenceRegistry))?.ImplementationInstance
            is PersistenceRegistry existing)
            return existing;

        var registry = new PersistenceRegistry();
        services.AddSingleton(registry);
        return registry;
    }
}
```

Uso en el host (`Acme.Api/Program.cs`; composición completa en `05-modulo-de-ejemplo-y-composicion.md`):

```csharp
builder.Services.AddTransactionInterceptor<LoggingTransactionInterceptor>(); // optional observer
builder.Services.AddScoped<IAuditUserProvider, CurrentUserAuditProvider>();  // §11

foreach (var module in modules) module.RegisterServices(builder.Services, builder.Configuration);

builder.Services.AddEfPersistence<OrdersDbContext>();
builder.Services.AddEfPersistence<DocumentArchiveDbContext>();
builder.Services.AddReadOnlyPersistence<AuthorizationReadDbContext>();

builder.Services.AddSqlExecutors<OrdersDbContext>();          // Dapper, host only (R-005)
builder.Services.AddHostedService<PersistenceStartupValidator>(); // §8
```

```csharp
public static IServiceCollection AddTransactionInterceptor<T>(this IServiceCollection services)
    where T : class, ITransactionInterceptor
    => services.AddScoped<ITransactionInterceptor, T>();
```

---

## 8. Un escritor por tabla (R-002) comprobado por código

**Nivel 2 – Módulos.**

**Qué dice:** cada tabla física tiene un módulo dueño. Solo su contexto inserta, actualiza o borra. Otros módulos leen con proyecciones de lectura. *Por qué:* con una sola base de datos, sin esta regla cualquier módulo escribe en cualquier tabla. *Alternativas descartadas:* un único contexto con todo (sin fronteras), bases separadas por módulo (rompe FK, R-001).

Un guard que solo mira los `DbSet` no basta: se escapan las entidades mapeadas sin `DbSet` (la tabla de outbox), los contextos registrados sin `AddEfPersistence`, `ExecuteUpdate/Delete` y el SQL a mano. Esta versión cubre **todos los escritores EF** con tres piezas:

1. **Acceso declarado por tabla en cada contexto** (anotación de modelo): `ReadWrite` (dueño, por defecto), `InsertOnly` (puede insertar, no modificar ni borrar: productores de outbox), `ReadOnly` (proyección).
2. **`TableAccessGuardInterceptor`** (en cada contexto escribible): en `SaveChanges` lanza si hay cambios no permitidos por la anotación.
3. **`TableOwnershipValidator`**: construye los modelos de todos los contextos y comprueba que cada tabla tiene **como máximo un** contexto `ReadWrite`, y que toda tabla `InsertOnly` tiene exactamente un dueño `ReadWrite`. Se ejecuta al arrancar (contextos de ese host) y en un test de arquitectura (contextos de **todos** los hosts).

El SQL a mano (`ISqlCommandExecutor`) y `ExecuteUpdate/Delete` siguen fuera del alcance del interceptor: se controlan por revisión (G-02) y por la regla de §12.

```csharp
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.EntityFrameworkCore.Metadata;
using Microsoft.EntityFrameworkCore.Metadata.Builders;

namespace Acme.Shared.Persistence.EntityFramework.Ownership;

public enum TableAccess { ReadWrite, InsertOnly, ReadOnly }

public static class TableAccessExtensions
{
    public const string AnnotationName = "Acme:TableAccess";

    /// <summary>Declare how THIS context may touch the table. Call it in the runtime context's OnModelCreating,
    /// never inside a shared IEntityTypeConfiguration (it would leak into the migrations snapshot).</summary>
    public static EntityTypeBuilder<T> HasTableAccess<T>(this EntityTypeBuilder<T> builder, TableAccess access)
        where T : class
    {
        builder.HasAnnotation(AnnotationName, access);
        return builder;
    }

    public static TableAccess GetTableAccess(this IReadOnlyEntityType entityType)
    {
        // Owned types inherit the access of their owner.
        var root = entityType;
        while (root.FindOwnership() is { } ownership) root = ownership.PrincipalEntityType;
        return root.FindAnnotation(AnnotationName)?.Value as TableAccess? ?? TableAccess.ReadWrite;
    }
}

/// <summary>Rejects writes that the context's declared table access does not allow.</summary>
public sealed class TableAccessGuardInterceptor : SaveChangesInterceptor
{
    public override InterceptionResult<int> SavingChanges(DbContextEventData eventData, InterceptionResult<int> result)
    {
        Guard(eventData.Context);
        return base.SavingChanges(eventData, result);
    }

    public override ValueTask<InterceptionResult<int>> SavingChangesAsync(
        DbContextEventData eventData, InterceptionResult<int> result, CancellationToken cancellationToken = default)
    {
        Guard(eventData.Context);
        return base.SavingChangesAsync(eventData, result, cancellationToken);
    }

    private static void Guard(DbContext? context)
    {
        if (context is null) return;

        foreach (var entry in context.ChangeTracker.Entries())
        {
            if (entry.State is EntityState.Unchanged or EntityState.Detached) continue;

            var access = entry.Metadata.GetTableAccess();
            var allowed = access switch
            {
                TableAccess.ReadWrite => true,
                TableAccess.InsertOnly => entry.State == EntityState.Added,
                _ => false,
            };

            if (!allowed)
                throw new InvalidOperationException(
                    $"{context.GetType().Name} may not {entry.State} '{entry.Metadata.DisplayName()}' " +
                    $"(table access: {access}). Only the owning module writes this table (R-002).");
        }
    }
}

public static class TableOwnershipValidator
{
    /// <param name="requireInsertOnlyOwner">True in the architecture test (all hosts' contexts present);
    /// false at startup (the owner may live in another host, e.g. the worker owns the outbox).</param>
    public static IReadOnlyList<string> FindViolations(IEnumerable<DbContext> contexts, bool requireInsertOnlyOwner)
    {
        var claims = contexts
            .SelectMany(ctx => ctx.Model.GetEntityTypes()
                .Where(e => e.GetTableName() is not null)          // views/keyless queries are not writes
                .Select(e => new
                {
                    Table = $"{e.GetSchema() ?? "dbo"}.{e.GetTableName()}",
                    Context = ctx.GetType().Name,
                    Access = e.GetTableAccess(),
                }))
            .GroupBy(c => new { c.Table, c.Context })
            .Select(g => new { g.Key.Table, g.Key.Context, Access = g.Min(c => c.Access) }) // ReadWrite wins
            .ToList();

        var violations = new List<string>();
        foreach (var table in claims.GroupBy(c => c.Table))
        {
            var owners = table.Where(c => c.Access == TableAccess.ReadWrite).Select(c => c.Context).ToList();
            if (owners.Count > 1)
                violations.Add($"{table.Key}: written by {string.Join(", ", owners)} (only one owner allowed).");

            if (requireInsertOnlyOwner && owners.Count == 0 && table.Any(c => c.Access == TableAccess.InsertOnly))
                violations.Add($"{table.Key}: InsertOnly producers but no ReadWrite owner.");
        }
        return violations;
    }
}
```

`Min` funciona porque el enum está ordenado `ReadWrite < InsertOnly < ReadOnly`.

Validación al arrancar (falla rápido en el host):

```csharp
public sealed class PersistenceStartupValidator(IServiceProvider services, PersistenceRegistry registry) : IHostedService
{
    public Task StartAsync(CancellationToken ct)
    {
        using var scope = services.CreateScope();
        var contexts = registry.Contexts.Keys
            .Select(t => (DbContext)scope.ServiceProvider.GetRequiredService(t))
            .ToList();

        var violations = TableOwnershipValidator.FindViolations(contexts, requireInsertOnlyOwner: false);
        if (violations.Count > 0)
            throw new InvalidOperationException("Table ownership violations (R-002):\n" + string.Join("\n", violations));
        return Task.CompletedTask;
    }

    public Task StopAsync(CancellationToken ct) => Task.CompletedTask;
}
```

Test de arquitectura (construye los modelos sin conectar a la base de datos; el resto de tests de reglas en `06-testing-y-reglas-de-arquitectura.md`):

```csharp
public sealed class TableOwnershipTests
{
    [Fact]
    public void Every_table_has_at_most_one_writer_across_all_hosts()
    {
        DbContext[] contexts =
        [
            new OrdersDbContext(Offline<OrdersDbContext>()),
            new DocumentArchiveDbContext(Offline<DocumentArchiveDbContext>()),
            new OutboxDbContext(Offline<OutboxDbContext>()),               // worker-side owner of the outbox
            new OutboxOpsDbContext(Offline<OutboxOpsDbContext>()),         // Api ops: ReadOnly + InsertOnly redrive requests
            new IdempotencyDbContext(Offline<IdempotencyDbContext>()),
            new AuthorizationReadDbContext(Offline<AuthorizationReadDbContext>()),
        ];

        var violations = TableOwnershipValidator.FindViolations(contexts, requireInsertOnlyOwner: true);
        foreach (var c in contexts) c.Dispose();

        Assert.True(violations.Count == 0, string.Join("\n", violations));
    }

    // Only Model is read, so no connection is ever opened.
    private static DbContextOptions<T> Offline<T>() where T : DbContext
        => new DbContextOptionsBuilder<T>().UseSqlServer("Server=offline;Database=model-only;Trusted_Connection=True;").Options;
}
```

> Mejor aún: descubrir los contextos por reflexión (todos los tipos que heredan de `DbContext` en los ensamblados de módulos y compartidos, excepto el de migraciones) para que un módulo nuevo no se escape del test.

Contexto escribible del módulo dueño, con la tabla de outbox enlistada como `InsertOnly`:

```csharp
namespace Acme.Modules.DocumentArchive.Infrastructure.Persistence;

/// <summary>Runtime context of DocumentArchive. Owns docs.PendingDocuments; enlists outbox inserts only.</summary>
public sealed class DocumentArchiveDbContext(DbContextOptions<DocumentArchiveDbContext> options) : DbContext(options)
{
    public DbSet<PendingDocument> PendingDocuments => Set<PendingDocument>();   // owned aggregate => repository

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        base.OnModelCreating(modelBuilder);
        modelBuilder.ConfigureDocumentArchiveSchema();                 // shared with the migrations context (§14)

        // Maps outbox.OutboxMessage + outbox.ProcessedOperation as InsertOnly (defined in 04-outbox-e-idempotencia.md):
        // rows are enqueued atomically in THIS unit of work, but their lifecycle belongs to the worker.
        modelBuilder.ApplyOutboxProducer();

        modelBuilder.ApplySoftDeleteQueryFilters();                    // §11, last
    }
}
```

---

## 9. Contextos de solo lectura

**Nivel 2 – Módulos.** Para tablas que el módulo lee pero no posee (de otro módulo o de una aplicación heredada que sigue escribiéndolas).

Garantías, todas por código:

- `QueryTrackingBehavior.NoTracking` por defecto (no hace falta acordarse de `AsNoTracking`).
- Los cuatro `SaveChanges*` lanzan.
- `ReadOnlyCommandInterceptor` rechaza cualquier comando que no sea de lectura (`ExecuteUpdate`, `ExecuteDelete`, `ExecuteSql*`).
- Todas sus entidades quedan anotadas `ReadOnly` (el validador de §8 las ve).
- Sus tablas no entran nunca en migraciones: el contexto no se añade al contexto de diseño, y si la tabla es de un sistema externo, su configuración usa `ExcludeFromMigrations()`.

```csharp
using Acme.Shared.Persistence.EntityFramework.Ownership;
using Microsoft.EntityFrameworkCore;

namespace Acme.Shared.Persistence.EntityFramework.ReadOnly;

public abstract class ReadOnlyDbContext(DbContextOptions options) : DbContext(options)
{
    private string ReadOnlyMessage =>
        $"{GetType().Name} is read-only: it maps tables this module does not own. " +
        "Writes belong to the owning module's context (R-002).";

    protected override void OnConfiguring(DbContextOptionsBuilder optionsBuilder)
    {
        optionsBuilder.UseQueryTrackingBehavior(QueryTrackingBehavior.NoTracking);
        base.OnConfiguring(optionsBuilder);
    }

    protected sealed override void OnModelCreating(ModelBuilder modelBuilder)
    {
        base.OnModelCreating(modelBuilder);
        ConfigureModel(modelBuilder);

        foreach (var entityType in modelBuilder.Model.GetEntityTypes())
            entityType.SetAnnotation(TableAccessExtensions.AnnotationName, TableAccess.ReadOnly);
    }

    /// <summary>Apply the read projections here.</summary>
    protected abstract void ConfigureModel(ModelBuilder modelBuilder);

    public sealed override int SaveChanges() => throw new InvalidOperationException(ReadOnlyMessage);
    public sealed override int SaveChanges(bool acceptAllChangesOnSuccess) => throw new InvalidOperationException(ReadOnlyMessage);
    public sealed override Task<int> SaveChangesAsync(CancellationToken cancellationToken = default)
        => throw new InvalidOperationException(ReadOnlyMessage);
    public sealed override Task<int> SaveChangesAsync(bool acceptAllChangesOnSuccess, CancellationToken cancellationToken = default)
        => throw new InvalidOperationException(ReadOnlyMessage);
}
```

```csharp
using System.Data.Common;
using Microsoft.EntityFrameworkCore.Diagnostics;

namespace Acme.Shared.Persistence.EntityFramework.ReadOnly;

/// <summary>EF runs ExecuteUpdate/ExecuteDelete/ExecuteSql* as non-queries: block them on read-only contexts.</summary>
public sealed class ReadOnlyCommandInterceptor : DbCommandInterceptor
{
    public override InterceptionResult<int> NonQueryExecuting(
        DbCommand command, CommandEventData eventData, InterceptionResult<int> result)
        => throw Blocked(eventData);

    public override ValueTask<InterceptionResult<int>> NonQueryExecutingAsync(
        DbCommand command, CommandEventData eventData, InterceptionResult<int> result, CancellationToken cancellationToken = default)
        => throw Blocked(eventData);

    private static InvalidOperationException Blocked(CommandEventData eventData)
        => new($"{eventData.Context?.GetType().Name} is read-only: non-query commands are not allowed.");
}
```

Ejemplo (módulo de servicio `Authorization` que lee usuarios/roles que escribe otra aplicación):

```csharp
public sealed class AuthorizationReadDbContext(DbContextOptions<AuthorizationReadDbContext> options)
    : ReadOnlyDbContext(options)
{
    public DbSet<UserAccount> Users => Set<UserAccount>();
    public DbSet<UserRole> UserRoles => Set<UserRole>();
    public DbSet<RolePermission> RolePermissions => Set<RolePermission>();

    protected override void ConfigureModel(ModelBuilder modelBuilder)
    {
        modelBuilder.ApplyConfiguration(new UserAccountReadConfiguration());
        modelBuilder.ApplyConfiguration(new UserRoleReadConfiguration());
        modelBuilder.ApplyConfiguration(new RolePermissionReadConfiguration());
        modelBuilder.ApplySoftDeleteQueryFilters();
    }
}

/// <summary>READ PROJECTION of identity.UserRoles (owner: external identity admin app). No schema-shaping API:
/// no HasIndex, no cascade rules, no schema overrides beyond what is needed to read.</summary>
internal sealed class UserRoleReadConfiguration : IEntityTypeConfiguration<UserRole>
{
    public void Configure(EntityTypeBuilder<UserRole> builder)
    {
        builder.ToTable("UserRoles", "identity", t => t.ExcludeFromMigrations());
        builder.HasKey(x => new { x.UserId, x.RoleId });
    }
}
```

Regla de las proyecciones de lectura (ADR-0003): **no declaran API que cambie esquema** (`HasIndex`, reglas de cascada, overrides de esquema) y se marcan como "READ PROJECTION" en el comentario, para que nadie las promocione a dueñas por accidente.

---

## 10. Registro de `DbContext`: reintentos, interceptores, conexión

**Nivel 1 – Base.** Un helper central, así reintentos, timeouts e interceptores no se repiten en cada módulo.

```csharp
using System.Data.Common;
using Acme.Shared.Persistence.EntityFramework.Auditing;
using Acme.Shared.Persistence.EntityFramework.Ownership;
using Acme.Shared.Persistence.EntityFramework.ReadOnly;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace Acme.Shared.Persistence.EntityFramework;

public static class DbContextRegistrationExtensions
{
    public const string DefaultConnectionStringName = "Default";

    public static IServiceCollection AddWritableDbContext<TContext>(
        this IServiceCollection services,
        string connectionStringName = DefaultConnectionStringName,
        bool shareConnection = false,
        Action<SqlServerDbContextOptionsBuilder>? sqlServer = null)
        where TContext : DbContext
    {
        services.TryAddSingleton(TimeProvider.System);
        services.TryAddScoped<AuditAndSoftDeleteInterceptor>();
        services.TryAddSingleton<TableAccessGuardInterceptor>();
        if (shareConnection) services.TryAddScoped(sp => new SharedSqlConnection(ConnectionString(sp, connectionStringName)));

        services.AddDbContext<TContext>((sp, options) =>
        {
            void Configure(SqlServerDbContextOptionsBuilder sql)
            {
                sql.EnableRetryOnFailure(maxRetryCount: 5, maxRetryDelay: TimeSpan.FromSeconds(10), errorNumbersToAdd: null);
                sql.CommandTimeout(30);
                sqlServer?.Invoke(sql);
            }

            if (shareConnection)
                options.UseSqlServer(sp.GetRequiredService<SharedSqlConnection>().Connection, Configure);
            else
                options.UseSqlServer(ConnectionString(sp, connectionStringName), Configure);

            // Order matters: audit/soft-delete first, then the ownership guard sees the final states.
            options.AddInterceptors(
                sp.GetRequiredService<AuditAndSoftDeleteInterceptor>(),
                sp.GetRequiredService<TableAccessGuardInterceptor>());
        });
        return services;
    }

    public static IServiceCollection AddReadOnlyDbContext<TContext>(
        this IServiceCollection services, string connectionStringName = DefaultConnectionStringName)
        where TContext : ReadOnlyDbContext
    {
        services.TryAddSingleton<ReadOnlyCommandInterceptor>();
        services.AddDbContext<TContext>((sp, options) => options
            .UseSqlServer(ConnectionString(sp, connectionStringName), sql =>
            {
                sql.EnableRetryOnFailure(maxRetryCount: 5, maxRetryDelay: TimeSpan.FromSeconds(10), errorNumbersToAdd: null);
                sql.CommandTimeout(30);
            })
            .UseQueryTrackingBehavior(QueryTrackingBehavior.NoTracking)
            .AddInterceptors(sp.GetRequiredService<ReadOnlyCommandInterceptor>()));
        return services;
    }

    private static string ConnectionString(IServiceProvider sp, string name)
        => sp.GetRequiredService<IConfiguration>().GetConnectionString(name)
           ?? throw new InvalidOperationException($"Missing ConnectionStrings:{name}");
}

/// <summary>One SqlConnection per scope shared by several contexts (only for the shared-transaction exception).
/// Disposed by DI at the end of the scope; EF does not own it.</summary>
public sealed class SharedSqlConnection(string connectionString) : IDisposable
{
    public DbConnection Connection { get; } = new SqlConnection(connectionString);
    public void Dispose() => Connection.Dispose();
}
```

Registro en el módulo (carpeta Infrastructure; el módulo llama al helper, el host llama a `AddEfPersistence`):

```csharp
public static class OrdersInfrastructureExtensions
{
    public static IServiceCollection AddOrdersInfrastructure(this IServiceCollection services)
    {
        services.AddWritableDbContext<OrdersDbContext>();
        services.AddScoped<IOrderReportQueries, OrderReportQueries>();
        return services;
        // No migrations at startup (R-010). No open-generic repository registration here.
    }
}
```

Notas sobre `EnableRetryOnFailure`:

- Cada `SaveChangesAsync` y cada consulta se reintentan solos ante errores transitorios.
- Con la estrategia de reintentos, **una transacción abierta a mano fuera de `strategy.ExecuteAsync` lanza** `InvalidOperationException`. Por eso `ExecuteInTransactionAsync` y la transacción compartida van dentro de la estrategia.
- Los interceptores Scoped (auditoría) se resuelven desde el `sp` del scope en el `AddDbContext((sp, options) => ...)`; el contexto y sus opciones son Scoped por defecto.

---

## 11. Auditoría y borrado lógico

**Nivel 1 – Base.** Regla **R-022**: cuando un módulo es dueño de una tabla con columnas de auditoría y/o `IsDeleted`, su entidad implementa `IAuditable`/`ISoftDeletable`, su contexto está registrado con `AddWritableDbContext` (que añade el interceptor) y aplica `ApplySoftDeleteQueryFilters()`. Lo comprueba un test de arquitectura (abajo).

*Por qué en el módulo dueño y no en el contexto de migraciones:* el contexto de diseño no se ejecuta nunca; marcar sus clases no produce ningún comportamiento. La regla se aplica donde se escribe.

### 11.1 Un solo interceptor (sin dependencia de orden)

Combinar soft delete y auditoría en un interceptor evita el error de registrarlos en orden inverso.

```csharp
using Acme.Shared.Contracts.Persistence;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.ChangeTracking;
using Microsoft.EntityFrameworkCore.Diagnostics;
using Microsoft.EntityFrameworkCore.Metadata;

namespace Acme.Shared.Persistence.EntityFramework.Auditing;

/// <summary>Converts deletes of ISoftDeletable into UPDATE IsDeleted = 1 and stamps IAuditable columns (UTC).</summary>
public sealed class AuditAndSoftDeleteInterceptor(TimeProvider clock, IAuditUserProvider auditUser) : SaveChangesInterceptor
{
    public override InterceptionResult<int> SavingChanges(DbContextEventData eventData, InterceptionResult<int> result)
    {
        Apply(eventData.Context);
        return base.SavingChanges(eventData, result);
    }

    public override ValueTask<InterceptionResult<int>> SavingChangesAsync(
        DbContextEventData eventData, InterceptionResult<int> result, CancellationToken cancellationToken = default)
    {
        Apply(eventData.Context);
        return base.SavingChangesAsync(eventData, result, cancellationToken);
    }

    private void Apply(DbContext? context)
    {
        if (context is null) return;

        DateTime? now = null;
        string? user = null;
        DateTime Now() => now ??= clock.GetUtcNow().UtcDateTime;
        string User() => user ??= auditUser.GetAuditUser();

        // Entries() runs DetectChanges first, so this snapshot already contains every Deleted entry:
        // explicit Remove(), children cascaded from a removed principal, and orphans removed from a
        // collection (e.g. order.RemoveLine(line)). All ISoftDeletable ones become soft deletes.
        foreach (var entry in context.ChangeTracker.Entries().ToList())
        {
            if (entry.State == EntityState.Deleted && entry.Entity is ISoftDeletable)
            {
                entry.State = EntityState.Unchanged;   // undo the delete...
                KeepOwnedAlive(entry);                 // ...including owned parts
                entry.Property(nameof(ISoftDeletable.IsDeleted)).CurrentValue = true; // only this column is modified
            }

            if (entry.Entity is not IAuditable) continue;

            switch (entry.State)
            {
                case EntityState.Added:
                    entry.Property(nameof(IAuditable.CreatedAtUtc)).CurrentValue = Now();
                    entry.Property(nameof(IAuditable.CreatedBy)).CurrentValue = User();
                    break;
                case EntityState.Modified:
                    entry.Property(nameof(IAuditable.ModifiedAtUtc)).CurrentValue = Now();
                    entry.Property(nameof(IAuditable.ModifiedBy)).CurrentValue = User();
                    entry.Property(nameof(IAuditable.CreatedAtUtc)).IsModified = false; // creation is immutable
                    entry.Property(nameof(IAuditable.CreatedBy)).IsModified = false;
                    break;
            }
        }
    }

    // Owned entities of a soft-deleted owner were cascaded to Deleted; bring them back.
    private static void KeepOwnedAlive(EntityEntry owner)
    {
        foreach (var navigation in owner.Navigations)
        {
            if (navigation.Metadata is not INavigation { TargetEntityType: var target } || !target.IsOwned()) continue;

            switch (navigation)
            {
                case ReferenceEntry { TargetEntry: { State: EntityState.Deleted } child }:
                    child.State = EntityState.Unchanged;
                    KeepOwnedAlive(child);
                    break;
                case CollectionEntry { CurrentValue: { } items }:
                    foreach (var item in items)
                    {
                        var child = owner.Context.Entry(item);
                        if (child.State != EntityState.Deleted) continue;
                        child.State = EntityState.Unchanged;
                        KeepOwnedAlive(child);
                    }
                    break;
            }
        }
    }
}
```

Se usa la API `entry.Property(...).CurrentValue` (no la asignación directa sobre la entidad) para que EF marque la columna como modificada sin depender de cuándo corre `DetectChanges`.

### 11.2 Quién escribe: `IAuditUserProvider`

```csharp
// Api: from the request user (ICurrentUser is defined in 02-dispatcher-y-pipeline.md).
internal sealed class CurrentUserAuditProvider(ICurrentUser currentUser) : IAuditUserProvider
{
    public string GetAuditUser() => string.IsNullOrWhiteSpace(currentUser.UserName) ? SystemAuditUser.Name : currentUser.UserName!;
}

// WorkerHost / background jobs: explicit system identity, never a silent fallback.
public sealed class SystemAuditUser : IAuditUserProvider
{
    public const string Name = "system";
    public string GetAuditUser() => Name;
}
```

> No envuelvas la resolución del usuario en un `try { } catch { return "system"; }` genérico: esconde configuraciones rotas y deja filas firmadas por "system" en peticiones autenticadas. Si en la API no hay usuario, que sea porque el endpoint es anónimo a propósito.

### 11.3 Filtro global de borrado lógico, compuesto con otros filtros

EF Core 10 tiene **filtros con nombre**: varios por entidad y se pueden desactivar por separado. No sustituyas el filtro de la entidad (`SetQueryFilter` sin nombre reemplaza cualquier filtro existente, por ejemplo uno de tenant).

```csharp
using System.Linq.Expressions;
using Acme.Shared.Contracts.Persistence;
using Microsoft.EntityFrameworkCore;

namespace Acme.Shared.Persistence.EntityFramework.Auditing;

public static class SoftDeleteModelBuilderExtensions
{
    public const string SoftDeleteFilter = "SoftDelete";

    /// <summary>Adds the named filter e => !e.IsDeleted to every root ISoftDeletable entity. Call LAST in OnModelCreating.</summary>
    public static ModelBuilder ApplySoftDeleteQueryFilters(this ModelBuilder modelBuilder)
    {
        var targets = modelBuilder.Model.GetEntityTypes()
            .Where(e => e.BaseType is null                       // filters live on the hierarchy root
                     && !e.IsOwned()                             // owned types cannot have filters
                     && typeof(ISoftDeletable).IsAssignableFrom(e.ClrType))
            .ToList();

        foreach (var entityType in targets)
        {
            var e = Expression.Parameter(entityType.ClrType, "e");
            var notDeleted = Expression.Not(Expression.Property(e, nameof(ISoftDeletable.IsDeleted)));
            modelBuilder.Entity(entityType.ClrType).HasQueryFilter(SoftDeleteFilter, Expression.Lambda(notDeleted, e));
        }
        return modelBuilder;
    }
}
```

Leer los borrados (solo ese filtro, el resto sigue activo):

```csharp
var withDeleted = await db.Orders
    .IgnoreQueryFilters([SoftDeleteModelBuilderExtensions.SoftDeleteFilter])
    .Where(o => o.CustomerId == customerId)
    .ToListAsync(ct);
```

**EF Core 8/9 (sin filtros con nombre):** combina con el filtro existente en vez de reemplazarlo:

```csharp
var existing = entityType.GetQueryFilter();
var body = existing is null
    ? notDeleted
    : Expression.AndAlso(ReplacingExpressionVisitor.Replace(existing.Parameters[0], e, existing.Body), notDeleted);
entityType.SetQueryFilter(Expression.Lambda(body, e));
// ReplacingExpressionVisitor: Microsoft.EntityFrameworkCore.Query
```

Detalles que hay que cuidar:

- **Índices únicos** sobre entidades con borrado lógico: filtra el índice para que un borrado no bloquee volver a crear el valor: `builder.HasIndex(o => o.Number).IsUnique().HasFilter("[IsDeleted] = 0");`
- **Hijos de un agregado soft-deletable:** son `ISoftDeletable` también (regla, ver §11.4). El interceptor convierte en borrado lógico tanto los hijos en cascada como los huérfanos. No uses `Restrict` para "protegerlos": rompe la eliminación de huérfanos.
- **`ExecuteUpdateAsync` / `ExecuteDeleteAsync` y el SQL a mano saltan los interceptores**: un `ExecuteDeleteAsync` sobre una tabla soft-deletable **borra de verdad** y no audita. Para borrados masivos usa un `ExecuteUpdateAsync` que ponga a mano los mismos campos:

```csharp
public static class SoftDeleteBulkExtensions
{
    /// <summary>Set-based soft delete. Interceptors do NOT run for ExecuteUpdate, so audit columns are set here.</summary>
    public static Task<int> SoftDeleteAsync<T>(this IQueryable<T> query, string user, DateTime utcNow, CancellationToken ct)
        where T : class, ISoftDeletable, IAuditable
        => query.ExecuteUpdateAsync(s => s
            .SetProperty(e => e.IsDeleted, true)
            .SetProperty(e => e.ModifiedAtUtc, utcNow)
            .SetProperty(e => e.ModifiedBy, user), ct);
}
```

### 11.4 Ejemplo: `Order` (entidad canónica en `05-modulo-de-ejemplo-y-composicion.md`)

La entidad `Order` completa (fábrica `Order.Create(externalReference, customerId, shippingAddress)`, `Number`, estados `Draft/Pending/Confirmed/Cancelled`, líneas) y su `OrderConfiguration` están en `05`. Aquí solo lo que afecta a auditoría y borrado lógico:

```csharp
public sealed class Order : IAuditable, ISoftDeletable
{
    // ... see 05 for the full aggregate (Create, AddLine, Confirm, Cancel, ...)

    // Stamped by AuditAndSoftDeleteInterceptor. Public setters so EF and the interceptor can write them;
    // the domain never sets them.
    public DateTime CreatedAtUtc { get; set; }
    public string CreatedBy { get; set; } = string.Empty;
    public DateTime? ModifiedAtUtc { get; set; }
    public string? ModifiedBy { get; set; }
    public bool IsDeleted { get; set; }
}
```

En `OrderConfiguration` (05), las partes ligadas a este apartado:

```csharp
builder.Property(o => o.CreatedBy).HasMaxLength(128).IsRequired();
builder.Property(o => o.ModifiedBy).HasMaxLength(128);

// Unique indexes ignore soft-deleted rows, so a deleted order does not block reusing its values.
builder.HasIndex(o => o.Number).IsUnique().HasFilter("[IsDeleted] = 0");
builder.HasIndex(o => new { o.CustomerId, o.ExternalReference }).IsUnique().HasFilter("[IsDeleted] = 0");
```

`OrdersDbContext` (05) aplica `ConfigureOrdersSchema()` y termina con `ApplySoftDeleteQueryFilters()`. Orders no produce mensajes de outbox; un módulo que sí los produce (`DocumentArchiveDbContext`, §8) añade `modelBuilder.ApplyOutboxProducer()` antes del filtro.

**Regla: los hijos de un agregado soft-deletable también son `ISoftDeletable`**, y la relación se queda en `DeleteBehavior.Cascade` (05: `OrderLine : ISoftDeletable`).

- *Por qué no `Restrict`:* en una relación requerida, quitar un hijo de la colección (`order.RemoveLine(line)`, usado en `07-orchestrators.md`) lo deja huérfano. EF solo lo marca `Deleted` si el borrado es `Cascade`/`ClientCascade`; con `Restrict` lanza al guardar ("the association ... has been severed"). `Restrict` protege las líneas pero rompe la edición del agregado.
- *Qué hace el interceptor:* con `Cascade`, `Remove(order)` marca las líneas cargadas `Deleted` (cascada inmediata, el valor por defecto) y `RemoveLine(line)` marca la línea `Deleted` (huérfano). Como `OrderLine` es `ISoftDeletable`, el interceptor convierte todas en `UPDATE ... IsDeleted = 1`: no hay `DELETE` físico ni de la cabecera ni de las líneas.
- *Límites:* solo se convierten los hijos **cargados**. Para borrar un pedido, cárgalo con sus líneas (`OrderWithLinesSpec`) antes de `Remove`; si no, las líneas no cargadas quedan con `IsDeleted = 0` (ocultas igualmente porque la cabecera está filtrada, pero visibles en consultas directas a `OrderLines`). No cambies `CascadeDeleteTiming`/`DeleteOrphansTiming` a `OnSaveChanges`.
- *Índices únicos de los hijos* filtrados por `IsDeleted = 0` también (05: `HasIndex(l => new { l.OrderId, l.Sku }).IsUnique().HasFilter("[IsDeleted] = 0")`), o una línea borrada impide volver a añadir el mismo SKU.
- El test de §11.5 `Cascade_children_of_soft_deletable_entities_are_soft_deletable` falla si un hijo en cascada no implementa `ISoftDeletable`.

### 11.5 Test de arquitectura de la convención

```csharp
public sealed class AuditSoftDeleteConventionTests
{
    public static TheoryData<DbContext> WritableContexts() =>
    [
        new OrdersDbContext(Offline<OrdersDbContext>()),
        new DocumentArchiveDbContext(Offline<DocumentArchiveDbContext>()),
    ];

    [Theory, MemberData(nameof(WritableContexts))]
    public void Entities_with_IsDeleted_implement_ISoftDeletable_and_have_the_named_filter(DbContext context)
    {
        var violations = context.Model.GetEntityTypes()
            .Where(e => e.BaseType is null && !e.IsOwned() && e.FindProperty("IsDeleted") is not null)
            .Where(e => !typeof(ISoftDeletable).IsAssignableFrom(e.ClrType)
                     || e.FindDeclaredQueryFilter(SoftDeleteModelBuilderExtensions.SoftDeleteFilter) is null)
            .Select(e => e.DisplayName())
            .ToList();

        Assert.True(violations.Count == 0, string.Join("\n", violations));
    }

    [Theory, MemberData(nameof(WritableContexts))]
    public void Cascade_children_of_soft_deletable_entities_are_soft_deletable(DbContext context)
    {
        // A non-soft-deletable child cascaded/orphaned from a soft-deleted parent would be physically deleted.
        var violations = context.Model.GetEntityTypes()
            .SelectMany(e => e.GetForeignKeys())
            .Where(fk => !fk.IsOwnership
                      && fk.DeleteBehavior is DeleteBehavior.Cascade or DeleteBehavior.ClientCascade
                      && typeof(ISoftDeletable).IsAssignableFrom(fk.PrincipalEntityType.ClrType)
                      && !typeof(ISoftDeletable).IsAssignableFrom(fk.DeclaringEntityType.ClrType))
            .Select(fk => $"{fk.PrincipalEntityType.DisplayName()} -> {fk.DeclaringEntityType.DisplayName()}")
            .ToList();

        Assert.True(violations.Count == 0, string.Join("\n", violations));
    }

    [Theory, MemberData(nameof(WritableContexts))]
    public void Entities_with_audit_columns_implement_IAuditable(DbContext context)
    {
        string[] columns = [nameof(IAuditable.CreatedAtUtc), nameof(IAuditable.CreatedBy), nameof(IAuditable.ModifiedAtUtc), nameof(IAuditable.ModifiedBy)];
        var violations = context.Model.GetEntityTypes()
            .Where(e => columns.All(c => e.FindProperty(c) is not null) && !typeof(IAuditable).IsAssignableFrom(e.ClrType))
            .Select(e => e.DisplayName())
            .ToList();

        Assert.True(violations.Count == 0, string.Join("\n", violations));
    }

    [Fact]
    public void Writable_contexts_resolved_from_DI_have_the_audit_and_guard_interceptors()
    {
        // Real registrations (not offline options): this is what catches an interceptor nobody wired.
        var services = new ServiceCollection();
        services.AddSingleton<IConfiguration>(new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?> { ["ConnectionStrings:Default"] = "Server=offline;Database=x" })
            .Build());
        services.AddSingleton<IAuditUserProvider, SystemAuditUser>();
        services.AddOrdersInfrastructure();
        services.AddDocumentArchiveInfrastructure();

        using var provider = services.BuildServiceProvider();
        using var scope = provider.CreateScope();

        foreach (var context in new DbContext[]
                 {
                     scope.ServiceProvider.GetRequiredService<OrdersDbContext>(),
                     scope.ServiceProvider.GetRequiredService<DocumentArchiveDbContext>(),
                 })
        {
            var interceptors = context.GetService<IDbContextOptions>()
                .FindExtension<CoreOptionsExtension>()?.Interceptors ?? [];
            Assert.Contains(interceptors, i => i is AuditAndSoftDeleteInterceptor);
            Assert.Contains(interceptors, i => i is TableAccessGuardInterceptor);
        }
    }

    private static DbContextOptions<T> Offline<T>() where T : DbContext
        => new DbContextOptionsBuilder<T>().UseSqlServer("Server=offline;Database=model-only;Trusted_Connection=True;").Options;
}
```

> `FindDeclaredQueryFilter(name)` es API de EF 10; en EF 8/9 usa `GetQueryFilter() is not null`. Para no mantener listas a mano, descubre los contextos y las extensiones `Add<Module>Infrastructure` por convención (ver `06-testing-y-reglas-de-arquitectura.md`).

---

## 12. SQL a mano: executors Dapper

**Nivel 1 – Base.** Implementación en `Acme.Shared.Persistence.Dapper`, registrada **solo** desde el host.

```csharp
using System.Data.Common;
using Acme.Shared.Persistence.Executors;
using Dapper;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage;
using Microsoft.Extensions.DependencyInjection;

namespace Acme.Shared.Persistence.Dapper;

/// <summary>Uses the context's connection and joins its current EF transaction, if any.</summary>
internal sealed class DapperSqlQueryExecutor<TContext>(TContext db) : ISqlQueryExecutor<TContext>
    where TContext : DbContext
{
    public async Task<IReadOnlyList<T>> QueryAsync<T>(string sql, object? parameters = null, CancellationToken ct = default)
        => (await RunAsync(c => Connection.QueryAsync<T>(c), sql, parameters, ct)).AsList();

    public Task<T?> QueryFirstOrDefaultAsync<T>(string sql, object? parameters = null, CancellationToken ct = default)
        => RunAsync(c => Connection.QueryFirstOrDefaultAsync<T>(c), sql, parameters, ct);

    public Task<T?> QuerySingleOrDefaultAsync<T>(string sql, object? parameters = null, CancellationToken ct = default)
        => RunAsync(c => Connection.QuerySingleOrDefaultAsync<T>(c), sql, parameters, ct);

    private DbConnection Connection => db.Database.GetDbConnection();

    // Reads outside a transaction get the same transient-fault retries as EF queries.
    private Task<TOut> RunAsync<TOut>(Func<CommandDefinition, Task<TOut>> run, string sql, object? parameters, CancellationToken ct)
    {
        var command = SqlCommands.Create(db, sql, parameters, ct);
        return db.Database.CurrentTransaction is null
            ? db.Database.CreateExecutionStrategy().ExecuteAsync(() => run(command))
            : run(command);
    }
}

/// <summary>Not auto-retried: a non-idempotent command could be applied twice. Retry by running it inside
/// IUnitOfWork.ExecuteInTransactionAsync. Bypasses EF interceptors (no audit, no soft delete).</summary>
internal sealed class DapperSqlCommandExecutor<TContext>(TContext db) : ISqlCommandExecutor<TContext>
    where TContext : DbContext
{
    public Task<int> ExecuteAsync(string sql, object? parameters = null, CancellationToken ct = default)
        => db.Database.GetDbConnection().ExecuteAsync(SqlCommands.Create(db, sql, parameters, ct));
}

internal static class SqlCommands
{
    public static CommandDefinition Create(DbContext db, string sql, object? parameters, CancellationToken ct)
        => new(sql, parameters,
               transaction: db.Database.CurrentTransaction?.GetDbTransaction(),
               commandTimeout: db.Database.GetCommandTimeout(),   // same timeout as EF
               cancellationToken: ct);
}

public static class SqlExecutorServiceCollectionExtensions
{
    /// <summary>Host-only wiring (R-005): modules never reference this project.</summary>
    public static IServiceCollection AddSqlExecutors<TContext>(this IServiceCollection services)
        where TContext : DbContext
    {
        services.AddScoped<ISqlQueryExecutor<TContext>, DapperSqlQueryExecutor<TContext>>();
        services.AddScoped<ISqlCommandExecutor<TContext>, DapperSqlCommandExecutor<TContext>>();
        return services;
    }
}
```

Uso: el SQL vive en una clase de consulta tipada dentro de Infrastructure; el handler solo ve el puerto.

```csharp
// Application/Ports
public interface IOrderBacklogQuery
{
    Task<IReadOnlyList<BacklogRow>> GetBacklogAsync(string customerId, CancellationToken ct);
}

// Infrastructure/Queries/Reports — window function: not expressible cleanly in LINQ (ADR-0013 App. E)
internal sealed class OrderBacklogSqlQuery(ISqlQueryExecutor<OrdersDbContext> sql) : IOrderBacklogQuery
{
    private const string Sql = """
        SELECT o.Id AS OrderId, o.Number, o.CreatedAtUtc,
               ROW_NUMBER() OVER (PARTITION BY o.Status ORDER BY o.CreatedAtUtc) AS QueuePosition
        FROM orders.Orders o
        WHERE o.CustomerId = @CustomerId AND o.Status IN ('Draft', 'Pending') AND o.IsDeleted = 0
        """;   // raw SQL ignores EF query filters: repeat IsDeleted = 0 explicitly

    public Task<IReadOnlyList<BacklogRow>> GetBacklogAsync(string customerId, CancellationToken ct)
        => sql.QueryAsync<BacklogRow>(Sql, new { CustomerId = customerId }, ct);
}
```

---

## 13. Política EF vs Dapper y reglas de consultas (ADR-0013)

**Nivel 1 – Base** (reglas) / **Nivel 2** (inventario por slice en migraciones de código heredado).

### 13.1 Qué forma de lectura usar

| Necesidad | Camino | Ejemplo |
|---|---|---|
| Una entidad por id, sin includes | `IReadRepository<T>.GetByIdAsync` | `orders.GetByIdAsync(id)` |
| Lectura no trivial expresable en LINQ (filtro, orden, include, proyección, paginación) | **Specification** (por defecto) | `OpenOrdersByCustomerSpec` |
| Varias consultas compuestas, datos de varios módulos, agregados/informes, lógica tras materializar | **Puerto de consulta con intención** | `IOrderReportQueries` |
| CTE, recursivas, funciones de ventana, PIVOT, CROSS APPLY, tablas temporales/TVP, listas IN enormes, SQL de EF demostrablemente malo, procedimiento almacenado existente | **Consulta SQL tipada** sobre `ISqlQueryExecutor<TContext>` | `OrderBacklogSqlQuery` |
| Escritura masiva en tablas propias | `ExecuteUpdate/Delete` o `ISqlCommandExecutor` (solo dueño) | purga, cierre masivo |

**Evidencia antes de elegir SQL** (una de tres): intento con EF/spec documentado que falla; imposibilidad estructural (CTE, ventana...); evidencia estructural de rendimiento (plan inaceptable). *Por qué:* el SQL a mano acopla al esquema y pierde tipado; EF es el camino por defecto. *Alternativa descartada:* "casi todo en SQL" (deuda de mantenimiento) y "todo como specification" (ceremonia inútil para by-id).

Anti-patrones prohibidos en contratos de Application:

```csharp
IQueryable<T> Query();
Task<List<T>> GetAllAsync();
Task<List<T>> FindByPredicate(Expression<Func<T, bool>> predicate);
```

### 13.2 Reglas de consultas (las que más importan)

1. **Lecturas sin tracking por defecto.** `IReadRepository<T>` y los contextos de solo lectura ya lo hacen; en puertos de consulta escribe `AsNoTracking()`.
2. **Proyecta en SQL.** `Specification<T, TResult>` con `Select`, o `Select` a DTO en el puerto. No cargues la entidad para mapear después (y nunca blobs que no vas a usar).
3. **Filtra antes de materializar.** Nada de `AsEnumerable()` / `ToList()` antes de `Where` (regla 17 de ADR-0013) salvo justificación escrita.
4. **N+1:** no hay lazy loading (no uses proxies). Carga relacionados con `Include` o con una segunda consulta por lote (`Where(x => ids.Contains(x.Id))`), nunca una consulta por elemento en un bucle.
5. **Explosión cartesiana:** con dos o más `Include` de colecciones, `AsSplitQuery()` (en la spec: `Query.AsSplitQuery()`), o proyecta.
6. **Paginación:** siempre `OrderBy` estable (+ desempate por clave) antes de `Skip/Take`; para tablas muy grandes, paginación por clave (`Where(o => o.CreatedAtUtc < cursor)`).
7. **Agrupación en la base de datos** cuando reduce filas (recuentos, sumas, informes); en memoria solo si el conjunto ya está cargado, es pequeño y acotado, y está documentado.
8. **Predicados "sargables":** no `ToUpper()`/funciones sobre columnas en `Where`; usa la intercalación de la base de datos o una columna normalizada.
9. **Listas `Contains` muy grandes** (miles de valores): EF las parametriza, pero a partir de cierto tamaño usa una TVP o tabla temporal vía executor.
10. **`CancellationToken` en todas las llamadas** y `TagWith(...)` en consultas de puertos/informes para encontrarlas en el profiler.
11. **Compiled queries** solo con evidencia de ruta caliente.
12. **SQL siempre parametrizado**; concatenar valores es un bloqueante (regla 24).
13. **El SQL a mano no aplica filtros globales**: repite `IsDeleted = 0` y cualquier otro filtro.

### 13.3 Las 25 reglas de ADR-0013 (resumen)

1 comportamiento antes que optimización · 2 inventariar cada consulta · 3 camino asignado antes de implementar · 4 handlers sin `DbContext` · 5 `IQueryable` no sale de Infrastructure · 6 puertos devuelven resultados materializados · 7 lecturas EF no triviales = specification con nombre · 8 agrupados/informes = puerto con intención · 9 "simple" = una entidad, sin includes, por id · 10 SQL solo por executors o servicios tipados · 11 SQL justificado · 12 SQL no rompe propiedad de escritura · 13 consulta que EF no traduce = bloqueante del slice · 14 evidencia estructural (N+1, cartesiana, joins sin índice, sin límite) = paquete de optimización explícito · 15 cambios de índice/esquema = revisión aparte · 16 lecturas cruzadas respetan propiedad · 17 nada se materializa antes de filtrar sin justificar · 18 agrupar en BD si reduce · 19 agrupar en memoria solo acotado y justificado · 20 estimar traducción y optimización por separado · 21 consulta reescrita = validar el SQL generado · 22 specs sin mapeo, autorización, efectos ni servicios · 23 una intención por spec · 24 SQL parametrizado · 25 clasificación revisable.

### 13.4 Inventario de consultas (al migrar código heredado)

Una entrada por consulta del flujo que se migra, en el blueprint del slice:

```yaml
query_id: "ORDERS-Q-001"
module: "Orders"
legacy_location: "OrderRepository.GetOpenOrders"
entrypoint: "GET /api/v1/orders?customerId="
query_purpose: "Open orders of a customer, paged"
business_criticality: high          # critical | high | medium | low
entities_tables_involved: [orders.Orders, orders.OrderLines]
uses_includes: true
uses_projection: false
uses_grouping: false
uses_pagination: true
materialization_points: ["ToList before Where (legacy)"]
translation_risk: translation_high   # translation_blocker | _high | _medium | _low | _none
performance_risk: optimization_medium # optimization_critical | _high | _medium | _low | _none
n_plus_one_risk: none
cross_module_read_projection: false
recommended_target: ardalis_specification  # simple_ef_query_port | ardalis_specification | purpose_specific_query_port | sql_executor_typed_query | existing_stored_procedure | requires_policy_decision | defer
target_artifact: "OpenOrdersByCustomerSpec"
sql_review_required: true
index_review_required: false
notes: "Legacy filtered in memory; move filter to SQL, keep ordering identical."
```

Escalas: **traducción** `blocker` (evaluación en cliente, GroupBy en cliente: bloquea el slice) > `high` (GroupBy multinivel, funciones de texto/fecha en predicados, `AsEnumerable()` antes de filtrar) > `medium` (3+ joins, GroupBy con agregados, Contains con subconsulta) > `low` > `none`. **Optimización** `critical` (timeouts, cargas sin límite de tablas grandes, cadenas de Include profundas) > `high` (N+1, cartesiana, consulta en bucle, IN > 1000) > `medium` (falta AsNoTracking, columnas de más) > `low` > `none`.

---

## 14. Migraciones

**Nivel 1 – Base** (sin auto-migrate, comprobación de deriva) / **Nivel 2** (contexto de diseño central).

### 14.1 Qué estrategia elegir

| Situación | Estrategia | Motivo |
|---|---|---|
| Una base de datos compartida, FK entre módulos, o base existente | **Un contexto de diseño central** (`Acme.Persistence.Migrations`) que agrega las configuraciones de los dueños | Un solo historial y un solo snapshot; los conflictos de propiedad aparecen como configuración duplicada; las FK entre módulos se modelan. |
| Proyecto nuevo, un esquema por módulo, sin FK entre módulos | Migraciones **por contexto** con historial propio: `sql.MigrationsHistoryTable("__EFMigrationsHistory", "orders")` | Cada módulo evoluciona solo. Coste: varias cadenas de migraciones que desplegar en orden. |

En los dos casos los contextos de solo lectura **nunca** generan migraciones.

### 14.2 Contexto de diseño central

```csharp
namespace Acme.Persistence.Migrations;

/// <summary>DESIGN-TIME ONLY schema authority. Never registered in DI, never referenced by runtime projects.</summary>
public sealed class AcmeMigrationsDbContext(DbContextOptions<AcmeMigrationsDbContext> options) : DbContext(options)
{
    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        base.OnModelCreating(modelBuilder);

        // Owner configurations, the SAME classes the runtime contexts apply (no copies, no drift).
        modelBuilder.ConfigureOrdersSchema();
        modelBuilder.ConfigureDocumentArchiveSchema();
        modelBuilder.ConfigureSharedInfrastructureSchema();   // all outbox.* tables + infra.IdempotencyRecord (defined in 04)

        // Tables no module owns yet + legacy views, co-located POCO + configuration in this assembly.
        modelBuilder.ApplyConfigurationsFromAssembly(typeof(AcmeMigrationsDbContext).Assembly);
    }
}

public sealed class AcmeMigrationsDbContextFactory : IDesignTimeDbContextFactory<AcmeMigrationsDbContext>
{
    public AcmeMigrationsDbContext CreateDbContext(string[] args)
    {
        // Fail fast: never fall back to a hard-coded server.
        var connection = Environment.GetEnvironmentVariable("ACME_MIGRATIONS_CONNECTION")
            ?? throw new InvalidOperationException("Set ACME_MIGRATIONS_CONNECTION to generate or script migrations.");

        var options = new DbContextOptionsBuilder<AcmeMigrationsDbContext>()
            .UseSqlServer(connection, sql => sql.MigrationsAssembly(typeof(AcmeMigrationsDbContext).Assembly.FullName))
            .Options;
        return new AcmeMigrationsDbContext(options);
    }
}
```

> `has-pending-model-changes` y `migrations add` construyen el modelo sin conectar; puedes poner `ACME_MIGRATIONS_CONNECTION="Server=none;Database=none"` en CI.

Por qué cada módulo expone `Configure<Module>Schema()` en vez de que el contexto de diseño haga `ApplyConfigurationsFromAssembly(moduleAssembly)`: el escaneo del ensamblado del módulo también recogería sus proyecciones de lectura de tablas ajenas.

```xml
<!-- Acme.Persistence.Migrations.csproj — design-time only -->
<PropertyGroup><IsPackable>false</IsPackable></PropertyGroup>
<ItemGroup>
  <PackageReference Include="Microsoft.EntityFrameworkCore.SqlServer" />
  <PackageReference Include="Microsoft.EntityFrameworkCore.Design" PrivateAssets="all" />
</ItemGroup>
<ItemGroup>
  <ProjectReference Include="..\..\Shared\Acme.Shared.Persistence.EntityFramework\Acme.Shared.Persistence.EntityFramework.csproj" />
  <ProjectReference Include="..\..\Modules\Orders\Acme.Modules.Orders.csproj" />
  <ProjectReference Include="..\..\Modules\DocumentArchive\Acme.Modules.DocumentArchive.csproj" />
</ItemGroup>
```

Test de arquitectura: ningún proyecto de runtime (`Acme.Api`, `Acme.WorkerHost`, módulos) referencia `Acme.Persistence.Migrations` (ver `06-testing-y-reglas-de-arquitectura.md`).

### 14.3 Base de datos existente: baseline vacío (patrón "IgnoreChanges")

Cuando la base ya tiene el esquema, la primera migración no debe crear nada:

1. Modela en el proyecto de migraciones **todo** el esquema desplegado (tablas y vistas), no un subconjunto: si el grafo de FK está conectado, un subconjunto no da un snapshot sin diferencias y una tabla que falte saldrá luego como `CreateTable` espurio. Puedes hacerlo por fases: columnas y claves primero, FK después.
2. Desactiva temporalmente las tablas nuevas (outbox, idempotencia...), genera `dotnet ef migrations add InitialBaseline` y **vacía** `Up()` y `Down()`. Lo valioso es el snapshot (`.Designer.cs`), no las operaciones.
3. Reactiva las tablas nuevas y genera sus migraciones normales (`AddOutboxTables`...).
4. `has-pending-model-changes` debe quedar limpio.
5. Al desplegar, el script idempotente aplica `InitialBaseline` (no hace DDL, solo inserta su fila en `__EFMigrationsHistory`) y después las deltas.
6. Valida contra la base **autoritativa** (o una copia reciente): si el zero-diff falla, la base de pruebas está desactualizada; nunca "recortes el modelo" para que cuadre. Nunca apliques el baseline contra una base de pruebas antigua a la que le faltan tablas.
7. Cuando un módulo reclama una tabla, su POCO + configuración **se mueven** del proyecto de migraciones a la Infrastructure del módulo (mover, no reescribir) y el módulo la añade a su `Configure<Module>Schema()`.

```csharp
public partial class InitialBaseline : Migration
{
    /// <summary>Zero-diff baseline: the schema already exists. Only the snapshot matters. Never add DDL here.</summary>
    protected override void Up(MigrationBuilder migrationBuilder)
    {
        // Intentionally empty.
    }

    protected override void Down(MigrationBuilder migrationBuilder)
    {
        // Intentionally empty: pre-existing schema is not reversible.
    }
}
```

Vistas heredadas: tipos sin clave, EF no genera DDL para ellas (el DDL de vistas y procedimientos sigue en scripts SQL):

```csharp
public sealed class OrderBacklogView
{
    public Guid OrderId { get; set; }
    public string Number { get; set; } = string.Empty;
    public int QueuePosition { get; set; }
}

internal sealed class OrderBacklogViewConfiguration : IEntityTypeConfiguration<OrderBacklogView>
{
    public void Configure(EntityTypeBuilder<OrderBacklogView> builder)
    {
        builder.HasNoKey();
        builder.ToView("vw_OrderBacklog", "orders");
    }
}
```

Tablas de sistemas externos que se leen pero cuyo esquema no gestionamos: `ToTable("X", t => t.ExcludeFromMigrations())`.

### 14.4 CI: deriva del modelo (Gate G-09)

`dotnet ef migrations has-pending-model-changes` (EF 8+) devuelve código distinto de cero si las configuraciones no coinciden con el último snapshot. Debe ejecutarse en cada PR; sin pipeline que lo ejecute, la regla solo existe en papel.

```yaml
# .github/workflows/ci.yml (fragment) — equivalent steps in Azure DevOps/GitLab
- uses: actions/setup-dotnet@v4
  with:
    dotnet-version: '10.0.x'
- run: dotnet tool restore            # dotnet-ef pinned in .config/dotnet-tools.json
- run: dotnet build --configuration Release
- name: EF model drift check (G-09)
  env:
    ACME_MIGRATIONS_CONNECTION: "Server=none;Database=none"
  run: >
    dotnet ef migrations has-pending-model-changes
    --project src/Persistence/Acme.Persistence.Migrations
    --startup-project src/Persistence/Acme.Persistence.Migrations
    --no-build --configuration Release
```

G-09 bloquea además: una delta que crea, borra o renombra una tabla que existía en el baseline sin un cambio de esquema revisado y con dueño; y aplicar el baseline contra una base de pruebas desactualizada.

### 14.5 Despliegue (R-010)

- Nunca `Database.Migrate()` ni `EnsureCreated()` en el arranque de producción. *Por qué:* varias instancias compitiendo, permisos DDL en la cuenta de la aplicación, y un fallo de migración tumba el arranque.
- El pipeline genera y aplica un script idempotente, o un bundle:

```bash
dotnet ef migrations script --idempotent \
  --project src/Persistence/Acme.Persistence.Migrations \
  --startup-project src/Persistence/Acme.Persistence.Migrations \
  --output artifacts/migrate.sql
# or: dotnet ef migrations bundle --self-contained -r linux-x64 --output artifacts/efbundle
```

- Revisa el SQL generado en el PR cuando la delta toca tablas grandes (índices online, columnas `NOT NULL` con default).
- En desarrollo local sí se puede aplicar con `dotnet ef database update` contra tu base local.

---

## 15. Plantilla: mapa de propiedad de tablas

Guárdalo como `docs/data-access/table-ownership-map.md`. Solo se apuntan tablas con dueño **demostrado**; lo desconocido se anota como hueco, no se inventa. El mapa crece slice a slice.

```markdown
# Mapa de propiedad de tablas (R-002)

Cada tabla tiene un único módulo escritor. El resto solo lee (proyecciones de lectura / contextos de solo lectura).
Comprobado por: `TableOwnershipValidator` (arranque + test de arquitectura) y `TableAccessGuardInterceptor`.

## Propiedad demostrada

| Tabla (schema.tabla) | Módulo dueño | Contexto runtime (ReadWrite) | Otros contextos y acceso | Notas |
|---|---|---|---|---|
| `orders.Orders` | Orders | `OrdersDbContext` | `ReportingReadDbContext` (ReadOnly) | Soft delete + auditoría. |
| `orders.OrderLines` | Orders | `OrdersDbContext` | — | Se escribe a través del agregado `Order`. |
| `docs.PendingDocuments` | DocumentArchive | `DocumentArchiveDbContext` | — | Purga a los 90 días (worker). |
| `outbox.OutboxMessage` | Infra compartida (worker) | `OutboxDbContext` (WorkerHost) | `DocumentArchiveDbContext` (InsertOnly, y cualquier otro módulo productor); `OutboxOpsDbContext` (ReadOnly) | Claim, reintentos, parking, requeue y purga solo en el worker. Ver 04-outbox-e-idempotencia.md. |
| `outbox.ProcessedOperation` | Infra compartida (worker) | `OutboxDbContext` (WorkerHost) | `DocumentArchiveDbContext` (InsertOnly, y cualquier otro módulo productor); `OutboxOpsDbContext` (ReadOnly) | Marca de operación procesada, se guarda en el mismo `SaveChanges` que el negocio. El worker purga. |
| `outbox.OutboxAttempt` | Infra compartida (worker) | `OutboxDbContext` (WorkerHost) | `OutboxOpsDbContext` (ReadOnly) | Registro de intentos de entrega. |
| `outbox.OutboxRedriveRequest` | Infra compartida (worker) | `OutboxDbContext` (WorkerHost) | `OutboxOpsDbContext` (InsertOnly) | La API registra la petición del operador; el worker la cierra. |
| `infra.IdempotencyRecord` | Infra compartida | `IdempotencyDbContext` | — | Commit independiente a propósito. |

## Escritura canónica compartida

| Tablas | Escritor canónico | Regla |
|---|---|---|
| `billing.Invoice`, `billing.InvoiceLine` | Billing (capacidades por intención) | Otros módulos piden la factura por puerto; no construyen el grafo. |

## Tablas externas (solo lectura, fuera de migraciones)

| Tabla | Sistema que la escribe | Quién la lee | Mapeo |
|---|---|---|---|
| `identity.Users`, `identity.UserRoles` | Aplicación de administración de identidades | Authorization (`AuthorizationReadDbContext`) | `ExcludeFromMigrations()` |

## Huecos (no inventar)

- `legacy.CustomerNotes`: sin dueño. Vive en `Acme.Persistence.Migrations` hasta que un slice la reclame. Sin ruta de escritura nueva.
```

---

## Checklist de implementación

- [ ] `Acme.Shared.Persistence` solo referencia `Ardalis.Specification` (sin EF Core).
- [ ] `Acme.Shared.Persistence.Dapper` con `Dapper PrivateAssets="all"` y referenciado **solo** por los hosts.
- [ ] `IReadRepository<T>` sin `ListAsync()` sin spec; lee sin tracking. `IRepository<T>` lee con tracking y no guarda.
- [ ] `IUnitOfWork` sin `IQueryable`, `DbSet`, `DbContext` ni `IDisposable`; método `SaveChangesAsync`; propiedad `HasPendingChanges`.
- [ ] `ExecuteInTransactionAsync`: se une a la transacción activa, limpia el tracker al reintentar y en rollback, notifica a los `ITransactionInterceptor`, rollback con `CancellationToken.None`, `throw;`.
- [ ] `TransactionBehavior` delega en `IUnitOfWorkCoordinator`: descarta en fallo/excepción, guarda solo contextos con cambios, falla con más de un contexto sucio (salvo conexión compartida), rechaza comandos anidados.
- [ ] `AddEfPersistence<TContext>`: repos cerrados por entidad (`DbSet` público), una instancia de UoW por contexto (clave y sin clave apuntan a la misma), duplicados lanzan.
- [ ] Ningún registro abierto `IReadRepository<>` / `IRepository<>`.
- [ ] Todo contexto se registra con `AddWritableDbContext` / `AddReadOnlyDbContext` (`EnableRetryOnFailure`, timeout, interceptores).
- [ ] Contextos productores llaman a `modelBuilder.ApplyOutboxProducer()` (tablas de outbox `InsertOnly`, ver 04); `TableAccessGuardInterceptor` en todos los contextos escribibles.
- [ ] `PersistenceStartupValidator` en cada host y `TableOwnershipTests` con los contextos de todos los hosts.
- [ ] Contextos de solo lectura heredan de `ReadOnlyDbContext` y llevan `ReadOnlyCommandInterceptor`.
- [ ] Entidades dueñas con columnas de auditoría/`IsDeleted` implementan `IAuditable`/`ISoftDeletable`; `ApplySoftDeleteQueryFilters()` al final de `OnModelCreating`; filtro con nombre.
- [ ] `IAuditUserProvider` registrado en cada host (API: usuario de la petición; worker: `SystemAuditUser`).
- [ ] Índices únicos filtrados por `IsDeleted = 0` (también en los hijos); hijos de agregados soft-deletable son `ISoftDeletable` con `Cascade` (nunca `Restrict`).
- [ ] Borrados masivos con `SoftDeleteAsync` (no `ExecuteDeleteAsync`) en tablas soft-deletable.
- [ ] Executors Dapper: reintento en lecturas fuera de transacción, timeout de EF, `QueryFirstOrDefaultAsync` y `QuerySingleOrDefaultAsync` con semánticas distintas.
- [ ] Cada consulta del slice inventariada con camino asignado (R-014).
- [ ] Contexto de diseño central con factoría que falla sin variable de entorno; configuraciones de dueño compartidas con los contextos runtime.
- [ ] Base existente: `InitialBaseline` con `Up/Down` vacíos sobre el esquema completo; vistas `HasNoKey().ToView()`; externas `ExcludeFromMigrations()`.
- [ ] `has-pending-model-changes` ejecutándose de verdad en CI.
- [ ] Ningún `Migrate()`/`EnsureCreated()` en código de arranque; despliegue con script idempotente o bundle.
- [ ] Mapa de propiedad de tablas creado y actualizado en cada slice.

## Errores a evitar

- **El UoW libera el `DbContext` en `Dispose`.** El contexto es del contenedor; un `using` sobre el UoW mata el contexto compartido del scope. El UoW no implementa `IDisposable`.
- **`IUnitOfWork.GetDbSet<T>()` devolviendo `IQueryable`.** Saca EF a Application y rompe R-004 desde el propio puerto.
- **`ExecuteInTransactionAsync` sin guarda de anidamiento.** `BeginTransaction` lanza si ya hay una transacción en la conexión.
- **Reintentar con el tracker sucio.** La estrategia vuelve a ejecutar el delegado y duplica `Add`. `ChangeTracker.Clear()` al empezar cada reintento.
- **Rollback con el token cancelado.** Lanza `OperationCanceledException` y tapa el error original. Usa `CancellationToken.None`.
- **`ClearChangeTracker` hecho a mano** (Modified/Deleted → Unchanged sin restaurar valores, y detach mientras se enumera). Usa `ChangeTracker.Clear()`.
- **Interceptor de transacciones registrado que nadie invoca.** No es un interceptor de EF; si el UoW no lo llama, no hace nada. Se llama desde `ExecuteInTransactionAsync` y la transacción compartida.
- **Llamar `CommitAsync` a lo que solo es `SaveChangesAsync`.** Dentro de una transacción no confirma nada.
- **Registro con clave y sin clave como dos servicios distintos.** Dos instancias de UoW sobre el mismo contexto con estado diferente. Registra el concreto una vez y reenvía.
- **Commit secuencial de todos los contextos.** No es atómico (el primero queda confirmado si falla el segundo) y además persiste cambios accidentales de contextos que el comando no debía tocar. Guarda solo los que tienen cambios y falla con más de uno.
- **Guardar cuando el `Result` es fallido o tras una excepción** porque los cambios siguen en el tracker. Descartar siempre.
- **`IReadRepository<>` genérico abierto en un módulo.** Responde para entidades de otros contextos con el contexto equivocado; además entra en conflicto con el registro cerrado.
- **Guard de "un escritor" solo sobre `DbSet`.** Deja fuera la tabla de outbox, los contextos registrados a mano y los contextos de otros hosts. Usa acceso por tabla + validador de modelo.
- **Contexto de "solo lectura" por convención.** Sin `NoTracking`, sin `SaveChanges` que lance y sin bloquear `ExecuteUpdate/Delete`, acaba escribiendo.
- **Sin `EnableRetryOnFailure`.** Un fallo transitorio de red tumba la petición.
- **Interceptores de auditoría escritos y testeados pero nunca añadidos a ningún `AddDbContext`.** La convención existe solo en los tests. Registra con el helper y comprueba en un test que el interceptor está en las opciones del contexto.
- **Dos interceptores (soft delete y auditoría) cuyo orden importa.** Uno solo combinado.
- **Hijos de un agregado soft-deletable que no son `ISoftDeletable`.** La cascada o la eliminación de huérfanos los borra físicamente mientras la cabecera solo se marca. Hazlos `ISoftDeletable` y deja `Cascade`.
- **`Restrict` para proteger a los hijos de un agregado.** Rompe la eliminación de huérfanos: `RemoveLine(line)` en una relación requerida lanza al guardar.
- **`entry.State = Modified` en el soft delete.** Actualiza todas las columnas. Pasa a `Unchanged` y marca solo `IsDeleted`.
- **Filtro de soft delete con `SetQueryFilter` sin nombre.** Sustituye otros filtros (tenant) y falla en tipos derivados. Filtros con nombre (EF 10) o combinación de expresiones.
- **`ExecuteDeleteAsync` sobre tablas con borrado lógico.** Borra de verdad y no audita: los interceptores no corren en operaciones masivas.
- **`try/catch` genérico al resolver el usuario de auditoría.** Oculta configuraciones rotas; usa un proveedor explícito por host.
- **`CountAsync(spec)` aplicando `Skip/Take`.** Devuelve el tamaño de la página, no el total. `evaluateCriteriaOnly: true`.
- **`QuerySingleOrDefaultAsync` documentado como "primera fila".** Dapper lanza con varias filas; ofrece los dos métodos.
- **Executor SQL sin timeout ni reintentos** coherentes con EF.
- **Proyecciones de lectura con `HasIndex` o cascadas.** Declaran esquema en un módulo que no es dueño.
- **Entidad mapeada en el contexto runtime de un módulo cuya tabla no existe en la base ni en las migraciones.** Falla en ejecución con "Invalid object name"; toda tabla runtime debe estar en el contexto de diseño.
- **Factoría de diseño con un servidor de desarrollo real como valor por defecto.** Conecta a donde no debe; falla si falta la variable.
- **Comprobación de deriva documentada pero sin pipeline que la ejecute.**
- **Listas fijas de módulos en los tests de arquitectura.** Los módulos nuevos se escapan; descúbrelos por convención.
