# 06 · Testing y reglas de arquitectura

Estrategia de tests de la arquitectura: qué se prueba en cada nivel, cómo se provee la base de datos, dobles escritos a mano, fixtures de integración, smoke tests tras desplegar y **todas las reglas de arquitectura como tests de reflexión** que corren en cada build.

Léelo al montar los proyectos de test de una solución nueva, al añadir un módulo (para saber qué cubre ya el catálogo de reglas) o cuando una regla de `01`–`04`/`07` diga "lo comprueba un test de arquitectura". Los dobles y tests específicos del dispatcher y los behaviors están en `02-dispatcher-y-pipeline.md` §17; los de persistencia (propiedad de tablas, auditoría) en `03-persistencia-y-unit-of-work.md`; los de outbox en `04-outbox-e-idempotencia.md`. Aquí está la base común y el catálogo completo.

## Contenido

1. [Pirámide y proyectos de test](#1-pirámide-y-proyectos-de-test)
2. [Base de datos en tests: qué usar y cuándo](#2-base-de-datos-en-tests)
3. [Dobles escritos a mano](#3-dobles-escritos-a-mano)
4. [Tests unitarios (dominio, validadores, funciones puras)](#4-tests-unitarios)
5. [Tests de handler](#5-tests-de-handler)
6. [Integración HTTP con `WebApplicationFactory` + Testcontainers](#6-integración-http)
7. [Smoke tests tras desplegar](#7-smoke-tests)
8. [Librería de aserciones y convenciones de nombres](#8-aserciones-y-nombres)
9. [Reglas de arquitectura: enfoque y base reutilizable](#9-reglas-de-arquitectura-enfoque-y-base)
10. [Catálogo completo de reglas](#10-catálogo-completo-de-reglas)
11. [Reglas con código](#11-reglas-con-código)
12. [Reglas temporales durante una migración](#12-reglas-temporales)
13. [Opcional: cambios guiados por especificación](#13-opcional-cambios-guiados-por-especificación)
14. [Checklist de implementación](#checklist-de-implementación)
15. [Errores a evitar](#errores-a-evitar)

---

## 1. Pirámide y proyectos de test

| Nivel de test | Qué prueba | Base de datos | Velocidad | Adopción |
|---|---|---|---|---|
| **Arquitectura** | Capas, referencias prohibidas, orden real del pipeline, un escritor por tabla, convenciones EF | Ninguna (modelo EF offline) | ms | Nivel 1 (capas, pipeline) · Nivel 2 (módulos) · Nivel 3 (outbox) |
| **Unitario** | Entidades, validadores, funciones puras (diffs, cálculos), mapeos `Result`→HTTP | Ninguna | ms | Nivel 1 |
| **Handler** | Un handler u orchestrator con dobles a mano (`InMemoryRepository<T>`, `FakeClock`, `FakeCurrentUser`) | Ninguna | ms | Nivel 1 |
| **Behavior / dispatcher** | Orden, cortocircuitos, commit/rollback del pipeline (`02` §17) | Ninguna | ms | Nivel 1 |
| **Adaptador** | Un adaptador contra su dependencia real: consultas EF complejas, SQL a mano, ficheros, HTTP tipado | SQL Server en contenedor (o SQLite solo si es lectura simple) | s | Nivel 1–2 |
| **Integración HTTP** | Host real en memoria: middleware, autenticación, políticas, validación 400, transacción, ProblemDetails, OpenAPI | SQL Server en contenedor | s | Nivel 1 |
| **Smoke** | Una instancia desplegada: `/health/ready` y eco de `X-Correlation-Id` | La del entorno | s | Nivel 1 |

Proyectos (uno por responsabilidad, nombres `<Proyecto bajo prueba>.Tests`):

```
tests/
├── Acme.ArchitectureTests/            reglas de §10 (referencia Acme.Api y Acme.WorkerHost)
├── Acme.Shared.Application.Tests/     dispatcher y behaviors (02 §17)
├── Acme.Shared.Api.Tests/             middleware, mapeo Result→HTTP, manejadores de excepciones (TestServer)
├── Acme.Modules.Orders.Tests/         unitarios + handlers del módulo (InternalsVisibleTo)
├── Acme.Modules.FileStorage.Tests/    adaptador de ficheros contra un directorio temporal
├── Acme.IntegrationTests/             WebApplicationFactory<Program> + SQL Server en contenedor (una colección)
├── Acme.WorkerHost.Tests/             bucles del worker con FakeClock; outbox contra SQL Server real (04)
└── Acme.SmokeTests/                   HTTP contra un entorno desplegado; se saltan sin URL
```

csproj base (xUnit v3; las versiones van en `Directory.Packages.props`):

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>          <!-- xUnit v3 test projects are executables -->
    <IsPackable>false</IsPackable>
    <IsTestProject>true</IsTestProject>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.NET.Test.Sdk" />
    <PackageReference Include="xunit.v3" />
    <PackageReference Include="xunit.runner.visualstudio" />
    <PackageReference Include="AwesomeAssertions" />
  </ItemGroup>
</Project>
```

`Acme.IntegrationTests` añade `Microsoft.AspNetCore.Mvc.Testing`, `Testcontainers.MsSql` y `Respawn`; `Acme.ArchitectureTests` añade `Microsoft.AspNetCore.Mvc.Testing` (para la regla de políticas, AR-12).

> Si el equipo sigue en xUnit v2: `IAsyncLifetime` devuelve `Task`, no existe `Assert.SkipWhen` (usa el paquete `Xunit.SkippableFact` y `Skip.If`) ni `TestContext.Current`.

---

## 2. Base de datos en tests

### 2.1 Decisión

| Necesitas probar… | Usa | Por qué no lo otro |
|---|---|---|
| Lógica de handler/orchestrator | Dobles (`InMemoryRepository<T>`) | No hay SQL que probar; la base de datos solo añade lentitud. |
| Transacciones, commit único del pipeline, rollback ante `Result` fallido | **SQL Server en contenedor** | EF InMemory **no soporta transacciones**: `BeginTransaction` lanza (`TransactionIgnoredWarning` está configurado como error) o, si se silencia, no hace nada y el test pasa sin probar nada. |
| Reintentos (`EnableRetryOnFailure`, estrategia de ejecución) | **SQL Server en contenedor** | InMemory y SQLite no tienen estrategia de reintentos de SQL Server. |
| Outbox, claim concurrente, idempotencia, purga | **SQL Server en contenedor** | Necesitan `UPDLOCK/READPAST`, índices únicos filtrados y orden real de `DateTimeOffset` (`04`). SQLite no tiene esas pistas de bloqueo y no ordena `DateTimeOffset`. |
| Restricciones únicas, FKs, índices filtrados, `rowversion` | **SQL Server en contenedor** | InMemory no aplica restricciones; SQLite no tiene `rowversion` ni los mismos filtros. |
| SQL a mano (`ISqlQueryExecutor`), `ExecuteUpdate/Delete` | **SQL Server en contenedor** | InMemory no ejecuta SQL ni bulk updates. |
| Una consulta de lectura sencilla de un adaptador (joins, filtros) | SQLite en memoria, aceptable | Más rápido de montar. Ojo: SQLite ignora los esquemas (`orders.Orders` → `Orders`) y compara texto distinto. Si dudas, contenedor. |
| Nunca | **EF InMemory** | Da falsa confianza en todo lo que importa (transacciones, restricciones, SQL). |

Regla práctica: **todo lo que pase por `TransactionBehavior`, `IUnitOfWork`, outbox o idempotencia se prueba contra SQL Server real**.

### 2.2 Fixture de SQL Server con Testcontainers

Un contenedor por ejecución (colección compartida), migraciones aplicadas una vez y base de datos limpiada entre tests con Respawn.

```csharp
using Acme.Persistence.Migrations;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using Respawn;
using Testcontainers.MsSql;

namespace Acme.IntegrationTests.Infrastructure;

/// <summary>
/// One SQL Server container per test run. Migrations are applied ONCE with the same migrations assembly the
/// deployment pipeline uses (03), so tests run against the real schema. Applying migrations here is fine:
/// R-010 forbids it at application startup, not in test fixtures.
/// </summary>
public sealed class SqlServerFixture : IAsyncLifetime
{
    private readonly MsSqlContainer _container = new MsSqlBuilder()
        .WithImage("mcr.microsoft.com/mssql/server:2022-latest")
        .Build();

    private Respawner? _respawner;

    public string ConnectionString { get; private set; } = string.Empty;

    public async ValueTask InitializeAsync()
    {
        await _container.StartAsync();

        // A dedicated database instead of master.
        var builder = new SqlConnectionStringBuilder(_container.GetConnectionString()) { InitialCatalog = "acme_tests" };
        ConnectionString = builder.ConnectionString;

        var options = new DbContextOptionsBuilder<AcmeMigrationsDbContext>()
            .UseSqlServer(ConnectionString)
            .Options;
        await using (var migrations = new AcmeMigrationsDbContext(options))
        {
            await migrations.Database.MigrateAsync();
        }

        // Tables owned by external systems (ExcludeFromMigrations) are created by a seed script in the test project.
        await SeedExternalTablesAsync();

        _respawner = await Respawner.CreateAsync(ConnectionString, new RespawnerOptions
        {
            DbAdapter = DbAdapter.SqlServer,
            TablesToIgnore = ["__EFMigrationsHistory"],
        });
    }

    /// <summary>Deletes all rows (keeps schema). Call at the start of each test that writes.</summary>
    public Task ResetAsync() => _respawner!.ResetAsync(ConnectionString);

    public async ValueTask DisposeAsync() => await _container.DisposeAsync();

    private async Task SeedExternalTablesAsync()
    {
        var script = await File.ReadAllTextAsync(Path.Combine(AppContext.BaseDirectory, "Sql", "external-identity-tables.sql"));
        await using var connection = new SqlConnection(ConnectionString);
        await connection.OpenAsync();
        await using var command = new SqlCommand(script, connection);
        await command.ExecuteNonQueryAsync();
    }
}
```

> Con Testcontainers recientes, si `new MsSqlBuilder()` aparece como obsoleto, usa el constructor que recibe la imagen. Con `TreatWarningsAsErrors` un aviso de obsolescencia rompe el build.

Notas:
- Las tablas excluidas de migraciones (identidad, sistemas externos) no las crea `MigrateAsync`: un script `.sql` del proyecto de test las crea (`<None Include="Sql\*.sql" CopyToOutputDirectory="PreserveNewest" />`).
- `ResetAsync` al **principio** de cada test que escribe, no al final: si un test falla a medias, el siguiente empieza limpio igualmente.
- CI necesita Docker. Si un agente de CI no lo tiene, el test **debe fallar o saltarse explícitamente** (`Assert.SkipWhen(!DockerAvailable, "...")`), nunca degradarse a SQLite en silencio.

### 2.3 SQLite para un adaptador de lectura simple

```csharp
namespace Acme.Modules.Authorization.Tests;

/// <summary>Per-test SQLite in-memory database. One open connection keeps it alive (Mode=Memory;Cache=Shared).</summary>
internal sealed class SqliteDatabase : IAsyncDisposable
{
    private readonly SqliteConnection _keepAlive;

    private SqliteDatabase(string connectionString, SqliteConnection keepAlive)
    {
        ConnectionString = connectionString;
        _keepAlive = keepAlive;
    }

    public string ConnectionString { get; }

    public static async Task<SqliteDatabase> CreateAsync<TSeedContext>(Func<DbContextOptions<TSeedContext>, TSeedContext> factory)
        where TSeedContext : DbContext
    {
        var connectionString = $"DataSource=db-{Guid.NewGuid():N};Mode=Memory;Cache=Shared";
        var keepAlive = new SqliteConnection(connectionString);
        await keepAlive.OpenAsync();

        await using var seed = factory(new DbContextOptionsBuilder<TSeedContext>().UseSqlite(connectionString).Options);
        await seed.Database.EnsureCreatedAsync();

        return new SqliteDatabase(connectionString, keepAlive);
    }

    public ValueTask DisposeAsync() => _keepAlive.DisposeAsync();
}
```

Si el contexto bajo prueba es de solo lectura (`ReadOnlyDbContext`, `03` §9), crea un **contexto de siembra solo para tests** que mapee las mismas tablas y claves **sin** reutilizar las configuraciones que llaman a `ExcludeFromMigrations()`: `EnsureCreated()` usa el mismo diferenciador de modelos que las migraciones y omite esas tablas.

---

## 3. Dobles escritos a mano

Sin librerías de mocking (Moq, NSubstitute, FakeItEasy): los dobles son clases pequeñas, explícitas, que se leen y se depuran como código normal y no se rompen al renombrar métodos. Los dobles del pipeline (`HandlerCalls`, `RecordingTracer`, `BehaviorA/B`, `FixedRequestContext`) están en `02` §17.1; aquí los de Application y persistencia. Viven en un proyecto compartido `tests/Acme.Testing` que referencian los demás proyectos de test.

### 3.1 `InMemoryRepository<T>`

Implementa los dos puertos de `03` §3.1 evaluando las specifications de Ardalis en memoria.

```csharp
using Acme.Shared.Persistence;
using Ardalis.Specification;

namespace Acme.Testing;

/// <summary>
/// In-memory IRepository{T} for handler and orchestrator tests. Evaluates Ardalis specifications in memory
/// (Where, OrderBy, Skip/Take, Select). Includes and AsTracking are no-ops: entities are always "tracked".
/// It never saves: SaveCalls stays 0 unless the code under test commits through <see cref="UnitOfWork"/>,
/// which handlers and orchestrators must never do (only the pipeline or a worker commits).
/// </summary>
public sealed class InMemoryRepository<T> : IRepository<T> where T : class
{
    private readonly List<T> _items;
    private readonly InMemorySpecificationEvaluator _evaluator = InMemorySpecificationEvaluator.Default;

    public InMemoryRepository(params IEnumerable<T> seed) => _items = [.. seed];

    public IReadOnlyList<T> Items => _items;
    public List<T> Added { get; } = [];
    public List<T> Removed { get; } = [];

    /// <summary>Pass this where the code under test needs an IUnitOfWork (workers).</summary>
    public FakeUnitOfWork UnitOfWork { get; } = new(typeof(T).Name);

    public int SaveCalls => UnitOfWork.SaveCalls;

    public Task<T?> GetByIdAsync<TId>(TId id, CancellationToken ct = default) where TId : notnull
    {
        var property = typeof(T).GetProperty("Id")
            ?? throw new NotSupportedException($"{typeof(T).Name} has no Id property; use a specification.");
        return Task.FromResult(_items.FirstOrDefault(e => Equals(property.GetValue(e), id)));
    }

    public Task<T?> FirstOrDefaultAsync(ISpecification<T> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification).FirstOrDefault());

    public Task<TResult?> FirstOrDefaultAsync<TResult>(ISpecification<T, TResult> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification).FirstOrDefault());

    public Task<T?> SingleOrDefaultAsync(ISingleResultSpecification<T> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification).SingleOrDefault());

    public Task<TResult?> SingleOrDefaultAsync<TResult>(
        ISingleResultSpecification<T, TResult> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification).SingleOrDefault());

    public Task<IReadOnlyList<T>> ListAsync(ISpecification<T> specification, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<T>>(_evaluator.Evaluate(_items, specification).ToList());

    public Task<IReadOnlyList<TResult>> ListAsync<TResult>(ISpecification<T, TResult> specification, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<TResult>>(_evaluator.Evaluate(_items, specification).ToList());

    // Same contract as EfRepository: the count ignores Skip/Take.
    public Task<int> CountAsync(ISpecification<T> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification, evaluateCriteriaOnly: true).Count());

    public Task<bool> AnyAsync(ISpecification<T> specification, CancellationToken ct = default) =>
        Task.FromResult(_evaluator.Evaluate(_items, specification, evaluateCriteriaOnly: true).Any());

    public void Add(T entity) { _items.Add(entity); Added.Add(entity); UnitOfWork.MarkDirty(); }
    public void AddRange(IEnumerable<T> entities) { foreach (var e in entities) Add(e); }
    public void Update(T entity) => UnitOfWork.MarkDirty();
    public void Remove(T entity) { _items.Remove(entity); Removed.Add(entity); UnitOfWork.MarkDirty(); }
    public void RemoveRange(IEnumerable<T> entities) { foreach (var e in entities.ToList()) Remove(e); }
}
```

> `evaluateCriteriaOnly` existe en Ardalis.Specification 8+. En versiones anteriores, evalúa una spec de filtro separada para el recuento.

### 3.2 `FakeUnitOfWork`

Implementa el `IUnitOfWork` de `03` §3.2 (`SaveChangesAsync`, no `CommitAsync`).

```csharp
using Acme.Shared.Persistence;

namespace Acme.Testing;

public sealed class FakeUnitOfWork(string name = "fake") : IUnitOfWork
{
    private bool _dirty;

    public string Name { get; } = name;
    public bool HasPendingChanges => _dirty;
    public bool HasActiveTransaction { get; private set; }

    public int SaveCalls { get; private set; }
    public int TransactionCalls { get; private set; }
    public int DiscardCalls { get; private set; }

    /// <summary>Make the next SaveChangesAsync throw (simulate a DB failure).</summary>
    public Exception? FailNextSaveWith { get; set; }

    public void MarkDirty() => _dirty = true;

    public Task<int> SaveChangesAsync(CancellationToken ct = default)
    {
        if (FailNextSaveWith is { } ex)
        {
            FailNextSaveWith = null;
            throw ex;
        }

        SaveCalls++;
        var written = _dirty ? 1 : 0;
        _dirty = false;
        return Task.FromResult(written);
    }

    public async Task<TResult> ExecuteInTransactionAsync<TResult>(
        Func<CancellationToken, Task<TResult>> operation,
        Func<TResult, bool>? shouldCommit = null,
        CancellationToken ct = default)
    {
        TransactionCalls++;
        HasActiveTransaction = true;
        try
        {
            var result = await operation(ct);
            if (shouldCommit is not null && !shouldCommit(result)) DiscardChanges();
            return result;
        }
        finally
        {
            HasActiveTransaction = false;
        }
    }

    public void DiscardChanges()
    {
        DiscardCalls++;
        _dirty = false;
    }
}
```

### 3.3 `FakeClock`

```csharp
namespace Acme.Testing;

/// <summary>Deterministic TimeProvider. Production code takes TimeProvider (registered as TimeProvider.System).</summary>
public sealed class FakeClock(DateTimeOffset start) : TimeProvider
{
    private DateTimeOffset _now = start;

    public FakeClock() : this(new DateTimeOffset(2030, 1, 15, 9, 0, 0, TimeSpan.Zero)) { }

    public override DateTimeOffset GetUtcNow() => _now;

    public override TimeZoneInfo LocalTimeZone => TimeZoneInfo.Utc;

    public void Advance(TimeSpan by) => _now = _now.Add(by);

    public void Set(DateTimeOffset now) => _now = now;
}
```

Para código que usa `Task.Delay(..., timeProvider)` o temporizadores, `FakeTimeProvider` de `Microsoft.Extensions.TimeProvider.Testing` dispara los temporizadores al avanzar; es una librería de dobles oficial, no de mocking, y es aceptable.

### 3.4 `FakeCurrentUser`, `FakeIdentityResolver`, `FakeUserPermissionsQuery`

```csharp
using Acme.Shared.Contracts.Authorization;

namespace Acme.Testing;

public sealed record FakeCurrentUser(string UserId = "customer-1", string UserName = "Test User", string? Email = "customer-1@example.test")
    : ICurrentUser;

/// <summary>Maps the test authentication subject straight to a local user. No identity tables needed.</summary>
public sealed class FakeIdentityResolver : IIdentityResolver
{
    public Task<CurrentUserData?> ResolveAsync(ExternalIdentity identity, CancellationToken ct) =>
        Task.FromResult<CurrentUserData?>(new CurrentUserData(identity.Subject, identity.Subject, identity.Email));
}

/// <summary>Grants permission codes per user id. Thread-safe: integration tests share the host.</summary>
public sealed class FakeUserPermissionsQuery : IUserPermissionsQuery
{
    private readonly ConcurrentDictionary<string, HashSet<string>> _granted = new(StringComparer.Ordinal);

    public void Grant(string userId, params string[] codes)
    {
        var set = _granted.GetOrAdd(userId, _ => new HashSet<string>(StringComparer.Ordinal));
        lock (set) { set.UnionWith(codes); }
    }

    public void Clear() => _granted.Clear();

    public Task<bool> HasAnyPermissionAsync(string userId, IReadOnlySet<string> permissionCodes, CancellationToken ct)
    {
        if (!_granted.TryGetValue(userId, out var set)) return Task.FromResult(false);
        lock (set) { return Task.FromResult(set.Overlaps(permissionCodes)); }
    }
}
```

### 3.5 HTTP tipado: `StubHttpMessageHandler`

Para adaptadores HTTP tipados (gestor documental externo, ERP externo), en lugar de mockear el cliente, se sustituye el handler de mensajes:

```csharp
namespace Acme.Testing;

public sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
{
    public List<HttpRequestMessage> Requests { get; } = [];

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        Requests.Add(request);
        return Task.FromResult(respond(request));
    }
}
```

```csharp
var stub = new StubHttpMessageHandler(_ => new HttpResponseMessage(HttpStatusCode.Created)
{
    Content = JsonContent.Create(new { documentId = "doc-123" }),
});
var client = new ExternalDmsClient(new HttpClient(stub) { BaseAddress = new Uri("https://dms.example.test/") });
```

---

## 4. Tests unitarios

### 4.1 Entidad

```csharp
namespace Acme.Modules.Orders.Tests.Domain;

public sealed class OrderTests
{
    [Fact]
    public void Create_starts_as_draft_with_generated_number()
    {
        var order = Order.Create("EXT-1", "customer-1", "Street 1");

        order.Status.Should().Be(OrderStatus.Draft);
        order.Number.Should().StartWith("ORD-").And.HaveLength(16);
        order.Id.Should().NotBeEmpty();
    }

    [Fact]
    public void UpdateDetails_reports_no_change_when_the_value_is_the_same()
    {
        var order = Order.Create("EXT-1", "customer-1", "Street 1");

        order.UpdateDetails("Street 1").Should().BeFalse();
        order.UpdateDetails("Street 2").Should().BeTrue();
        order.ShippingAddress.Should().Be("Street 2");
    }

    [Fact]
    public void Confirm_without_lines_is_an_invariant_violation()
    {
        var order = Order.Create("EXT-1", "customer-1", "Street 1");

        var act = order.Confirm;

        act.Should().Throw<InvalidOperationException>().WithMessage("*has no lines*");
    }
}
```

### 4.2 Validador

```csharp
namespace Acme.Modules.Orders.Tests.Application;

public sealed class PlaceOrderValidatorTests
{
    private readonly PlaceOrderValidator _sut = new();

    [Fact]
    public void Reports_every_failure_at_once_with_camel_case_members()
    {
        var command = new PlaceOrderCommand("", "", [new("SKU-A", 0, 1m), new("sku-a", 1, -1m)]);

        var failures = _sut.Validate(command).ToList();

        failures.Select(f => f.Member).Should().BeEquivalentTo(
            "customerId", "shippingAddress", "lines", "lines[0].quantity", "lines[1].unitPrice");
        failures.Should().OnlyContain(f => f.Code != null && f.Code.StartsWith("orders."));
    }

    [Fact]
    public void A_valid_command_has_no_failures()
    {
        var command = new PlaceOrderCommand("customer-1", "Street 1", [new("SKU-A", 2, 10m)]);

        _sut.Validate(command).Should().BeEmpty();
    }
}
```

Funciones puras (diffs de colecciones, cálculos): ejemplos en `07-orchestrators.md` §11.

---

## 5. Tests de handler

El handler se construye a mano con dobles. Se comprueba el `Result` y el estado de los dobles, **y que nada guardó** (el commit es del pipeline).

```csharp
namespace Acme.Modules.Orders.Tests.Application;

public sealed class CancelOrderHandlerTests
{
    private readonly FakeCurrentUser _user = new("customer-1");

    [Fact]
    public async Task Cancels_an_owned_order_without_saving()
    {
        var order = Order.Create("EXT-1", "customer-1", "Street 1");
        var orders = new InMemoryRepository<Order>(order);
        var sut = new CancelOrderHandler(orders, _user);

        var result = await sut.HandleAsync(new CancelOrderCommand(order.Id), TestContext.Current.CancellationToken);

        result.IsSuccess.Should().BeTrue();
        order.Status.Should().Be(OrderStatus.Cancelled);
        orders.SaveCalls.Should().Be(0); // TransactionBehavior commits, not the handler
    }

    [Fact]
    public async Task Returns_not_found_for_an_unknown_order()
    {
        var sut = new CancelOrderHandler(new InMemoryRepository<Order>(), _user);

        var result = await sut.HandleAsync(new CancelOrderCommand(Guid.NewGuid()), TestContext.Current.CancellationToken);

        result.IsFailure.Should().BeTrue();
        result.Error.Type.Should().Be(ErrorType.NotFound);
        result.Error.Code.Should().Be("orders.not_found");
    }

    [Fact]
    public async Task Refuses_an_order_of_another_customer()
    {
        var order = Order.Create("EXT-1", "customer-2", "Street 1");
        var sut = new CancelOrderHandler(new InMemoryRepository<Order>(order), _user);

        var result = await sut.HandleAsync(new CancelOrderCommand(order.Id), TestContext.Current.CancellationToken);

        result.Error.Type.Should().Be(ErrorType.Forbidden);
        order.Status.Should().Be(OrderStatus.Draft);
    }
}
```

Handler de query con specification de proyección (la spec se evalúa de verdad en memoria):

```csharp
public sealed class GetOrderByIdHandlerTests
{
    [Fact]
    public async Task Projects_the_order_with_lines_sorted_by_sku()
    {
        var order = Order.Create("EXT-1", "customer-1", "Street 1");
        order.AddLine("SKU-B", 1, 5m);
        order.AddLine("SKU-A", 2, 3m);
        var sut = new GetOrderByIdHandler(new InMemoryRepository<Order>(order));

        var result = await sut.HandleAsync(new GetOrderByIdQuery(order.Id), TestContext.Current.CancellationToken);

        result.Value.Number.Should().Be(order.Number);
        result.Value.Lines.Select(l => l.Sku).Should().Equal("SKU-A", "SKU-B");
    }
}
```

El test de handler **no** prueba la traducción a SQL de la spec. Si la proyección es compleja (subconsultas, agregados), añade un test de adaptador contra SQL Server (§2.2).

---

## 6. Integración HTTP

### 6.1 La factoría

Host real (`Program`) con la base de datos del contenedor, autenticación de test y puertos de identidad/permisos sustituidos. No hace falta tocar registros de EF: los módulos leen la cadena de conexión de `IConfiguration` de forma diferida, así que basta con sobrescribir la configuración.

```csharp
namespace Acme.IntegrationTests.Infrastructure;

public sealed class AcmeApiFactory : WebApplicationFactory<Program>, IAsyncLifetime
{
    private readonly SqlServerFixture _database = new();

    public FakeUserPermissionsQuery Permissions { get; } = new();

    public SqlServerFixture Database => _database;

    public async ValueTask InitializeAsync() => await _database.InitializeAsync();

    protected override void ConfigureWebHost(IWebHostBuilder builder)
    {
        builder.UseEnvironment("Testing");

        // UseSetting is visible to code that reads builder.Configuration BEFORE Build() (the startup validator).
        // ConfigureAppConfiguration callbacks run too late for that.
        builder.UseSetting("ConnectionStrings:Default", _database.ConnectionString);
        builder.UseSetting("Authentication:Authority", "https://login.example.test/");
        builder.UseSetting("Authentication:Audience", "api://acme-tests");
        builder.UseSetting("FileStorage:StorageRoot", Path.Combine(Path.GetTempPath(), "acme-tests", Guid.NewGuid().ToString("N")));
        builder.UseSetting("OpenApi:Enabled", "true");

        builder.ConfigureTestServices(services =>
        {
            // Test authentication scheme becomes the default: no network call to the OIDC provider.
            services.AddAuthentication(o =>
                {
                    o.DefaultAuthenticateScheme = TestAuthHandler.SchemeName;
                    o.DefaultChallengeScheme = TestAuthHandler.SchemeName;
                })
                .AddScheme<AuthenticationSchemeOptions, TestAuthHandler>(TestAuthHandler.SchemeName, _ => { });

            services.RemoveAll<IIdentityResolver>();
            services.AddScoped<IIdentityResolver, FakeIdentityResolver>();

            services.RemoveAll<IUserPermissionsQuery>();
            services.AddSingleton<IUserPermissionsQuery>(Permissions);
        });
    }

    /// <summary>Client authenticated as <paramref name="userId"/>. Null = anonymous.</summary>
    public HttpClient CreateClientFor(string? userId)
    {
        var client = CreateClient();
        if (userId is not null) client.DefaultRequestHeaders.Add(TestAuthHandler.UserHeader, userId);
        return client;
    }

    public override async ValueTask DisposeAsync()
    {
        await base.DisposeAsync();
        await _database.DisposeAsync();
    }
}

[CollectionDefinition(nameof(ApiCollection))]
public sealed class ApiCollection : ICollectionFixture<AcmeApiFactory>;
```

```csharp
namespace Acme.IntegrationTests.Infrastructure;

/// <summary>Authenticates the request as the user named in the X-Test-User header; no header = anonymous.</summary>
public sealed class TestAuthHandler(
    IOptionsMonitor<AuthenticationSchemeOptions> options,
    ILoggerFactory logger,
    UrlEncoder encoder) : AuthenticationHandler<AuthenticationSchemeOptions>(options, logger, encoder)
{
    public const string SchemeName = "Test";
    public const string UserHeader = "X-Test-User";

    protected override Task<AuthenticateResult> HandleAuthenticateAsync()
    {
        if (!Request.Headers.TryGetValue(UserHeader, out var values) || string.IsNullOrWhiteSpace(values.ToString()))
            return Task.FromResult(AuthenticateResult.NoResult());

        var userId = values.ToString();
        var identity = new ClaimsIdentity(
        [
            new Claim("sub", userId),
            new Claim(ClaimTypes.NameIdentifier, userId),
            new Claim("email", $"{userId}@example.test"),
        ], SchemeName);

        return Task.FromResult(AuthenticateResult.Success(
            new AuthenticationTicket(new ClaimsPrincipal(identity), SchemeName)));
    }
}
```

> Si una política fija el esquema (`policy.AuthenticationSchemes.Add(JwtBearerDefaults.AuthenticationScheme)`), el esquema por defecto no basta: registra el handler de test **con el nombre** de ese esquema. Por eso las políticas de este diseño no fijan esquema.

### 6.2 Tests

```csharp
namespace Acme.IntegrationTests.Orders;

[Collection(nameof(ApiCollection))]
public sealed class OrdersApiTests(AcmeApiFactory factory) : IAsyncLifetime
{
    private const string Customer = "customer-1";

    public async ValueTask InitializeAsync()
    {
        await factory.Database.ResetAsync();
        factory.Permissions.Clear();
        factory.Permissions.Grant(Customer, "orders.read", "orders.write");
    }

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    [Fact]
    public async Task Anonymous_request_is_rejected_with_401()
    {
        using var client = factory.CreateClientFor(null);

        var response = await client.GetAsync($"/api/v1/orders/{Guid.NewGuid()}", TestContext.Current.CancellationToken);

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }

    [Fact]
    public async Task Authenticated_user_without_the_permission_gets_403()
    {
        using var client = factory.CreateClientFor("no-permissions");

        var response = await client.PostAsJsonAsync("/api/v1/orders", ValidPlaceOrder(), TestContext.Current.CancellationToken);

        response.StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task Invalid_command_returns_400_with_every_failure_grouped_by_member()
    {
        using var client = factory.CreateClientFor(Customer);

        var response = await client.PostAsJsonAsync("/api/v1/orders",
            new { customerId = "", shippingAddress = "", lines = Array.Empty<object>() },
            TestContext.Current.CancellationToken);

        response.StatusCode.Should().Be(HttpStatusCode.BadRequest);
        response.Content.Headers.ContentType!.MediaType.Should().Be("application/problem+json");

        using var problem = JsonDocument.Parse(await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
        var errors = problem.RootElement.GetProperty("errors");
        errors.TryGetProperty("customerId", out _).Should().BeTrue();
        errors.TryGetProperty("shippingAddress", out _).Should().BeTrue();
        errors.TryGetProperty("lines", out _).Should().BeTrue();
    }

    [Fact]
    public async Task Placed_order_is_persisted_with_its_lines_and_can_be_read_back()
    {
        using var client = factory.CreateClientFor(Customer);

        var placed = await client.PostAsJsonAsync("/api/v1/orders", ValidPlaceOrder(), TestContext.Current.CancellationToken);
        placed.StatusCode.Should().Be(HttpStatusCode.OK);
        var orderId = await placed.Content.ReadFromJsonAsync<Guid>(TestContext.Current.CancellationToken);

        var read = await client.GetFromJsonAsync<OrderDto>($"/api/v1/orders/{orderId}", TestContext.Current.CancellationToken);

        read!.Lines.Should().HaveCount(2);
        read.Status.Should().Be(nameof(OrderStatus.Draft));
    }

    [Fact]
    public async Task A_business_failure_commits_nothing()
    {
        using var client = factory.CreateClientFor(Customer);
        var orderId = await PlaceAsync(client);
        (await client.PostAsync($"/api/v1/orders/{orderId}/cancel", null, TestContext.Current.CancellationToken))
            .StatusCode.Should().Be(HttpStatusCode.NoContent);

        // Second cancel: business failure (409). The pipeline must not commit anything.
        var second = await client.PostAsync($"/api/v1/orders/{orderId}/cancel", null, TestContext.Current.CancellationToken);
        second.StatusCode.Should().Be(HttpStatusCode.Conflict);

        await using var scope = factory.Services.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<OrdersDbContext>();
        var stored = await db.Orders.AsNoTracking().SingleAsync(o => o.Id == orderId, TestContext.Current.CancellationToken);
        stored.Status.Should().Be(OrderStatus.Cancelled);
        stored.ModifiedAtUtc.Should().NotBeNull();
    }

    [Fact]
    public async Task Response_echoes_the_correlation_id()
    {
        using var client = factory.CreateClientFor(Customer);
        using var request = new HttpRequestMessage(HttpMethod.Get, $"/api/v1/orders/{Guid.NewGuid()}");
        request.Headers.Add("X-Correlation-Id", "it-correlation-1");

        var response = await client.SendAsync(request, TestContext.Current.CancellationToken);

        response.Headers.GetValues("X-Correlation-Id").Should().ContainSingle().Which.Should().Be("it-correlation-1");
    }

    private static object ValidPlaceOrder() => new
    {
        customerId = Customer,
        shippingAddress = "Street 1",
        lines = new[] { new { sku = "SKU-A", quantity = 2, unitPrice = 10m }, new { sku = "SKU-B", quantity = 1, unitPrice = 5m } },
    };

    private static async Task<Guid> PlaceAsync(HttpClient client)
    {
        var response = await client.PostAsJsonAsync("/api/v1/orders", ValidPlaceOrder());
        return await response.Content.ReadFromJsonAsync<Guid>();
    }
}
```

Test del documento OpenAPI (los clientes se generan de él, así que es contrato):

```csharp
[Collection(nameof(ApiCollection))]
public sealed class OpenApiDocumentTests(AcmeApiFactory factory)
{
    [Fact]
    public async Task Each_module_has_its_own_document_with_response_schemas()
    {
        using var client = factory.CreateClientFor(null); // OpenAPI endpoints are anonymous

        var json = await client.GetStringAsync("/openapi/Orders.json", TestContext.Current.CancellationToken);

        json.Should().Contain("OrderDto").And.Contain("application/problem+json").And.Contain("\"409\"");
        json.Should().NotContain("replay-operations"); // ops endpoints live in the "operational" document
    }
}
```

### 6.3 Si tienes que sustituir el proveedor de EF

Solo cuando no puedes usar un contenedor (y aceptas lo que dejas sin probar). Desde EF Core 8, `AddDbContext<T>` **acumula** registros `IDbContextOptionsConfiguration<T>`: hay que quitar los dos tipos y aislar el proveedor nuevo.

```csharp
services.RemoveAll<DbContextOptions<OrdersDbContext>>();
services.RemoveAll<IDbContextOptionsConfiguration<OrdersDbContext>>();
var sqlite = new ServiceCollection().AddEntityFrameworkSqlite().BuildServiceProvider();
services.AddDbContext<OrdersDbContext>(o => o.UseSqlite(connectionString).UseInternalServiceProvider(sqlite));
```

Sin el segundo `RemoveAll` EF aplica las dos configuraciones a las mismas opciones y lanza "Only a single database provider can be registered" al primer acceso.

---

## 7. Smoke tests

Proyecto sin referencias a la solución: solo HTTP contra un entorno desplegado. Sin URL configurada, los tests **se saltan** (el `dotnet test` de la solución sigue en verde); con URL, un fallo devuelve código de salida distinto de cero y bloquea la publicación.

```csharp
namespace Acme.SmokeTests;

internal static class SmokeSettings
{
    public static string? BaseUrl => Environment.GetEnvironmentVariable("SMOKE_TARGET_BASE_URL");

    public static TimeSpan ReadinessTimeout => TimeSpan.FromSeconds(ReadInt("SMOKE_READINESS_TIMEOUT_SECONDS", 60));

    public static TimeSpan PollInterval => TimeSpan.FromSeconds(ReadInt("SMOKE_POLL_INTERVAL_SECONDS", 3));

    private static int ReadInt(string name, int fallback) =>
        int.TryParse(Environment.GetEnvironmentVariable(name), out var v) && v > 0 ? v : fallback;
}

public sealed class DeploymentSmokeTests
{
    private static HttpClient CreateClient(string baseUrl) =>
        new() { BaseAddress = new Uri(baseUrl.TrimEnd('/') + "/"), Timeout = TimeSpan.FromSeconds(15) };

    [Fact]
    public async Task Readiness_becomes_healthy_within_the_timeout()
    {
        var baseUrl = SmokeSettings.BaseUrl;
        Assert.SkipWhen(string.IsNullOrWhiteSpace(baseUrl), "SMOKE_TARGET_BASE_URL not set: no deployed instance to smoke.");

        using var client = CreateClient(baseUrl!);
        var deadline = DateTime.UtcNow + SmokeSettings.ReadinessTimeout;
        HttpStatusCode? last = null;

        while (DateTime.UtcNow < deadline)
        {
            try
            {
                var response = await client.GetAsync("health/ready", TestContext.Current.CancellationToken);
                if (response.StatusCode == HttpStatusCode.OK) return;
                last = response.StatusCode;
            }
            catch (HttpRequestException)
            {
                // Not up yet: keep polling until the deadline.
            }

            await Task.Delay(SmokeSettings.PollInterval, TestContext.Current.CancellationToken);
        }

        Assert.Fail($"/health/ready not Healthy within {SmokeSettings.ReadinessTimeout.TotalSeconds:N0}s (last status: {last?.ToString() ?? "no response"}).");
    }

    [Fact]
    public async Task Correlation_id_is_echoed()
    {
        var baseUrl = SmokeSettings.BaseUrl;
        Assert.SkipWhen(string.IsNullOrWhiteSpace(baseUrl), "SMOKE_TARGET_BASE_URL not set: no deployed instance to smoke.");

        using var client = CreateClient(baseUrl!);
        var correlationId = $"smoke-{Guid.NewGuid():N}";
        using var request = new HttpRequestMessage(HttpMethod.Get, "health/live");
        request.Headers.Add("X-Correlation-Id", correlationId);

        var response = await client.SendAsync(request, TestContext.Current.CancellationToken);

        response.Headers.TryGetValues("X-Correlation-Id", out var values).Should().BeTrue();
        values!.Single().Should().Be(correlationId);
    }
}
```

El pipeline de despliegue ejecuta `SMOKE_TARGET_BASE_URL=https://<entorno> dotnet test tests/Acme.SmokeTests` después de publicar, una vez por proceso (API y worker tienen su propio `/health/ready`).

---

## 8. Aserciones y nombres

### 8.1 Librería de aserciones

| Opción | Licencia | Comentario |
|---|---|---|
| **AwesomeAssertions** (recomendada) | Apache-2.0 | Fork comunitario de FluentAssertions 7 con la misma API (`.Should()`). Es la que usan los ejemplos de esta skill. |
| Shouldly | BSD-3 | API distinta (`ShouldBe`), igual de válida. |
| xUnit `Assert` | Apache-2.0 | Sin dependencia; más verbosa. Aceptable en tests de arquitectura. |
| FluentAssertions 8+ | **Comercial** (cambió de licencia en 2025) | Exige licencia de pago para uso comercial. No la añadas a un producto sin revisarlo con el equipo legal. |

Elige **una** y regístrala en un ADR o decision log. Mezclar `Assert.*` y `.Should()` en el mismo proyecto es aceptable solo como transición, con una tarea abierta para unificar.

### 8.2 Convenciones

- Proyecto: `<Proyecto bajo prueba>.Tests`; carpetas que reflejan las del proyecto (`Domain/`, `Application/`, `Api/`).
- Clase: `<TipoBajoPrueba>Tests` (`CancelOrderHandlerTests`) o `<Funcionalidad><Aspecto>Tests` (`OrdersApiTests`, `OpenApiDocumentTests`).
- Método: frase en snake_case que dice el comportamiento esperado, legible en el informe de CI:
  `Cancels_an_owned_order_without_saving`, `Invalid_command_returns_400_with_every_failure_grouped_by_member`, `No_module_references_another_module`.
- Cuerpo en tres bloques separados por una línea en blanco: preparar, actuar, comprobar. Una acción por test.
- Excepciones: `var act = () => ...; act.Should().Throw<...>()`; nunca `try/catch` en el test.
- `CancellationToken`: pasa `TestContext.Current.CancellationToken` (xUnit v3 lo pide con un analizador).
- Un test que comprueba una regla documentada cita su ID en el mensaje de aserción (`"(R-005)"`), no solo en un comentario.

---

## 9. Reglas de arquitectura: enfoque y base

### 9.1 Por qué reflexión propia y no NetArchTest/ArchUnitNET

| Criterio | Reflexión + IL propia | NetArchTest / ArchUnitNET |
|---|---|---|
| Dependencias | Ninguna | Una librería más (y su ritmo de versiones) |
| Mensajes | Exactamente los que quieres: lista de `Origen -> Destino` + ID de regla | Genéricos |
| Reglas no estructurales (orden del pipeline en DI, modelo EF, ficheros en disco, políticas registradas) | Sí | No las cubren |
| Inspección de cuerpos de método | Sí, con el lector de IL de §9.4 | Sí |

Ambas son válidas. Si el equipo ya usa ArchUnitNET, escribe con ella las reglas de capas y referencias (AR-01…AR-06, AR-13…AR-17) y mantén con reflexión propia las demás. Lo que **no** vale es mirar solo firmas: una dependencia prohibida usada solo dentro de un método (un `new SqlConnection(...)` o una extensión de EF) pasa desapercibida.

### 9.2 `ModuleAssemblies`: una sola fuente, derivada de `AcmeModules`

```csharp
using System.Reflection;
using Acme.Api;

namespace Acme.ArchitectureTests.Support;

/// <summary>
/// Module assemblies under test, derived from AcmeModules (the same list the API host composes, 05 §2.4).
/// Never maintain a second literal list here: AR-19 compares the catalog with the projects on disk.
/// </summary>
public static class ModuleAssemblies
{
    public const string ModulesRootNamespace = "Acme.Modules.";

    public static IReadOnlyList<Assembly> All { get; } = AcmeModules.Assemblies;

    public static IReadOnlySet<string> Names { get; } =
        All.Select(a => a.GetName().Name!).ToHashSet(StringComparer.Ordinal);

    /// <summary>xUnit theory data: one case per module (shown by name in the test report).</summary>
    public static TheoryData<string> ModuleNames => new(Names.Order());

    public static Assembly ByName(string assemblyName) =>
        All.Single(a => a.GetName().Name == assemblyName);

    /// <summary>"Orders" for any type in Acme.Modules.Orders.*; null for shared/framework types.</summary>
    public static string? ModuleOf(Type type)
    {
        var ns = type.Namespace ?? string.Empty;
        if (!ns.StartsWith(ModulesRootNamespace, StringComparison.Ordinal)) return null;
        var rest = ns[ModulesRootNamespace.Length..];
        var dot = rest.IndexOf('.');
        return dot < 0 ? rest : rest[..dot];
    }

    public static IEnumerable<Type> TypesOf(Assembly assembly)
    {
        try
        {
            return assembly.GetTypes();
        }
        catch (ReflectionTypeLoadException ex)
        {
            // A dependency marked PrivateAssets (e.g. Dapper in the Dapper project) may be missing from the
            // probing path. Only the types that failed are lost; name/namespace checks still work on the rest.
            return ex.Types.OfType<Type>();
        }
    }

    public static IEnumerable<Type> AllTypes() => All.SelectMany(TypesOf);
}
```

`07-orchestrators.md` §12 usa `ModuleAssemblies.All` y `ModuleAssemblies.ModuleOf(...)`.

### 9.3 `TypeDependencies`: firmas + cuerpos de método

```csharp
using System.Reflection;

namespace Acme.ArchitectureTests.Support;

/// <summary>
/// Every type a type depends on: its signature (base type, interfaces, fields, properties, constructor and method
/// parameters/returns, generic arguments, attributes) AND the types referenced from method bodies (IL).
/// Compiler-generated nested types (lambdas, async state machines) are separate types in the same namespace,
/// so scanning all types of a namespace covers them too.
/// </summary>
public static class TypeDependencies
{
    private const BindingFlags Declared = BindingFlags.Public | BindingFlags.NonPublic |
                                          BindingFlags.Instance | BindingFlags.Static | BindingFlags.DeclaredOnly;

    public static IReadOnlySet<Type> Of(Type type)
    {
        var found = new HashSet<Type>();

        void Add(Type? t)
        {
            if (t is null) return;
            if (t.HasElementType) { Add(t.GetElementType()); return; } // arrays, byref, pointers
            if (t.IsGenericParameter || !found.Add(t)) return;
            if (t.IsGenericType)
                foreach (var argument in t.GetGenericArguments()) Add(argument);
        }

        Add(type.BaseType);
        foreach (var i in type.GetInterfaces()) Add(i);
        foreach (var a in SafeAttributes(type)) Add(a.AttributeType);
        foreach (var f in type.GetFields(Declared)) Add(f.FieldType);
        foreach (var p in type.GetProperties(Declared)) Add(p.PropertyType);

        foreach (var method in type.GetMethods(Declared).Cast<MethodBase>().Concat(type.GetConstructors(Declared)))
        {
            if (method is MethodInfo mi) Add(mi.ReturnType);
            foreach (var p in method.GetParameters()) Add(p.ParameterType);

            foreach (var member in IlReader.ReferencedMembers(method))
            {
                switch (member)
                {
                    case Type t: Add(t); break;
                    case MethodBase m: Add(m.DeclaringType); if (m is MethodInfo r) Add(r.ReturnType); break;
                    case FieldInfo f: Add(f.DeclaringType); Add(f.FieldType); break;
                }
            }
        }

        return found;
    }

    private static IEnumerable<CustomAttributeData> SafeAttributes(Type type)
    {
        try { return type.GetCustomAttributesData(); }
        catch (Exception ex) when (ex is FileNotFoundException or TypeLoadException) { return []; }
    }
}
```

### 9.4 `IlReader`: tokens referenciados desde el IL

```csharp
using System.Reflection;
using System.Reflection.Emit;

namespace Acme.ArchitectureTests.Support;

/// <summary>Minimal IL walker: resolves the type/method/field tokens a method body references.</summary>
public static class IlReader
{
    private static readonly OpCode[] OneByte = new OpCode[0x100];
    private static readonly OpCode[] TwoByte = new OpCode[0x100];

    static IlReader()
    {
        foreach (var field in typeof(OpCodes).GetFields(BindingFlags.Public | BindingFlags.Static))
        {
            if (field.GetValue(null) is not OpCode op) continue;
            var value = (ushort)op.Value;
            if (op.Size == 1) OneByte[value] = op;
            else TwoByte[value & 0xFF] = op;
        }
    }

    public static IEnumerable<MemberInfo> ReferencedMembers(MethodBase method)
    {
        var il = GetIl(method);
        if (il is null) yield break;

        var typeArgs = method.DeclaringType is { IsGenericType: true } dt ? dt.GetGenericArguments() : null;
        var methodArgs = method is MethodInfo { IsGenericMethod: true } gm ? gm.GetGenericArguments() : null;

        var position = 0;
        while (position < il.Length)
        {
            var code = il[position++];
            var op = code == 0xFE ? TwoByte[il[position++]] : OneByte[code];

            switch (op.OperandType)
            {
                case OperandType.InlineNone:
                    break;
                case OperandType.ShortInlineBrTarget:
                case OperandType.ShortInlineI:
                case OperandType.ShortInlineVar:
                    position += 1;
                    break;
                case OperandType.InlineVar:
                    position += 2;
                    break;
                case OperandType.InlineI8:
                case OperandType.InlineR:
                    position += 8;
                    break;
                case OperandType.InlineSwitch:
                    var cases = BitConverter.ToInt32(il, position);
                    position += 4 + (cases * 4);
                    break;
                case OperandType.InlineMethod:
                case OperandType.InlineField:
                case OperandType.InlineType:
                case OperandType.InlineTok:
                    var token = BitConverter.ToInt32(il, position);
                    position += 4;
                    if (TryResolve(method.Module, token, typeArgs, methodArgs) is { } member) yield return member;
                    break;
                default: // InlineBrTarget, InlineI, InlineSig, InlineString, ShortInlineR: 4-byte operands
                    position += 4;
                    break;
            }
        }
    }

    private static byte[]? GetIl(MethodBase method)
    {
        try { return method.GetMethodBody()?.GetILAsByteArray(); }
        catch (Exception ex) when (ex is InvalidOperationException or NotSupportedException) { return null; }
    }

    private static MemberInfo? TryResolve(Module module, int token, Type[]? typeArgs, Type[]? methodArgs)
    {
        try { return module.ResolveMember(token, typeArgs, methodArgs); }
        catch (Exception ex) when (ex is ArgumentException or BadImageFormatException or TypeLoadException
                                       or FileNotFoundException or MissingMemberException)
        {
            return null; // unresolvable reference (missing optional dependency): ignore
        }
    }
}
```

### 9.5 `Violations`: un formato de mensaje para todas las reglas

```csharp
namespace Acme.ArchitectureTests.Support;

public static class Violations
{
    /// <summary>Types in <paramref name="sourceNamespace"/> that depend on types in any forbidden namespace prefix.</summary>
    public static IReadOnlyList<string> NamespaceDependencies(
        IEnumerable<Type> types, string sourceNamespace, IReadOnlyCollection<string> forbiddenPrefixes) =>
        types
            .Where(t => InNamespace(t, sourceNamespace))
            .SelectMany(t => TypeDependencies.Of(t).Select(d => (Source: t, Target: d)))
            .Where(x => forbiddenPrefixes.Any(p => InNamespace(x.Target, p)))
            .Select(x => $"  {Display(x.Source)}\n    -> {x.Target.FullName}")
            .Distinct()
            .Order()
            .ToList();

    public static bool InNamespace(Type type, string prefix)
    {
        var ns = type.Namespace ?? string.Empty;
        return ns == prefix || ns.StartsWith(prefix + ".", StringComparison.Ordinal);
    }

    /// <summary>Nested compiler-generated types are reported as their outer type (e.g. the endpoint class).</summary>
    public static string Display(Type type)
    {
        var outer = type;
        while (outer.DeclaringType is not null && outer.Name.Contains('<')) outer = outer.DeclaringType;
        return outer == type ? type.FullName! : $"{outer.FullName} (lambda/async)";
    }

    public static string Report(string rule, IReadOnlyCollection<string> violations) =>
        $"{rule}:\n{string.Join("\n", violations)}";
}
```

`InNamespace` compara por segmento completo (`Acme.Modules.Orders.Application` no casa con `Acme.Modules.Orders.ApplicationX`).

### 9.6 `OfflineDbContexts` y `RepositoryRoot`

```csharp
using System.Reflection;
using Acme.Persistence.Migrations;
using Acme.Shared.Idempotency;
using Acme.Shared.Outbox.EntityFramework;
using Microsoft.EntityFrameworkCore;

namespace Acme.ArchitectureTests.Support;

public static class OfflineDbContexts
{
    /// <summary>
    /// Every concrete DbContext in the module assemblies and the shared EF assembly (outbox, idempotency),
    /// discovered by convention, not listed by hand. Excludes the design-time migrations context.
    /// </summary>
    public static IReadOnlyList<Type> AllContextTypes() =>
        ModuleAssemblies.All
            .Append(typeof(OutboxDbContext).Assembly)        // OutboxDbContext (worker) + OutboxOpsDbContext (API), 04 §3
            .Append(typeof(IdempotencyDbContext).Assembly)   // 04 §8.2
            .SelectMany(ModuleAssemblies.TypesOf)
            .Where(t => t is { IsClass: true, IsAbstract: false } && typeof(DbContext).IsAssignableFrom(t))
            .Where(t => t != typeof(AcmeMigrationsDbContext))   // design-time only (03 §14)
            .Distinct()
            .ToList();

    /// <summary>Builds the EF model without opening a connection (only Model is read).</summary>
    public static DbContext Create(Type contextType)
    {
        var builderType = typeof(DbContextOptionsBuilder<>).MakeGenericType(contextType);
        var builder = (DbContextOptionsBuilder)Activator.CreateInstance(builderType)!;
        builder.UseSqlServer("Server=offline;Database=model-only;TrustServerCertificate=True");

        return (DbContext)(Activator.CreateInstance(contextType, builder.Options)
            ?? throw new InvalidOperationException(
                $"{contextType.Name} must have a public constructor taking only DbContextOptions<{contextType.Name}>."));
    }
}

public static class RepositoryRoot
{
    /// <summary>Walks up from the test output folder to the folder containing the solution file.</summary>
    public static string Find()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            if (dir.EnumerateFiles("*.sln").Any() || dir.EnumerateFiles("*.slnx").Any()) return dir.FullName;
        }

        throw new InvalidOperationException("Solution root not found above " + AppContext.BaseDirectory);
    }
}
```

---

## 10. Catálogo completo de reglas

Todas en `Acme.ArchitectureTests`. Las marcadas con ✎ tienen el código en §11; las demás, en el fichero indicado o con la misma forma que la ✎ más parecida.

### Nivel 1 – Base

| ID | Regla | Hace cumplir | Técnica |
|---|---|---|---|
| AR-01 ✎ | Domain no depende de Application, Infrastructure ni Api (de su módulo) | R-019 | Dependencias firma+IL por namespace, theory por módulo |
| AR-02 ✎ | Application no depende de Infrastructure ni Api | R-019 | Ídem |
| AR-03 ✎ | Application no depende de `Microsoft.EntityFrameworkCore` (ni en cuerpos de método) | R-003, R-004 | Ídem |
| AR-04 ✎ | Infrastructure no depende de Api | R-019 | Ídem |
| AR-05 ✎ | Domain no depende de ASP.NET Core, EF Core ni `Acme.Shared.Api`/`Persistence.EntityFramework` | R-019 | Ídem |
| AR-06 ✎ | Los endpoints (tipos de `.Api` salvo la clase del módulo) no dependen de `IRepository<>`, `IReadRepository<>`, `IUnitOfWork` ni `DbContext` | R-006, R-007 | Dependencias firma+IL |
| AR-07 | El host real registra los behaviors una vez y en el orden canónico Observability → Validation → Authorization → Idempotency → Transaction → OutboxEnqueue | ADR-0005, R-012, R-013 | `AddAcmeApi(...)` sobre un `ServiceCollection` y lectura de los `ServiceDescriptor` — código en `02` §17.4 |
| AR-08 ✎ | Cada tipo de petición (`IRequest<T>`) de los módulos tiene **exactamente un** handler | ADR-0005 | Reflexión sobre interfaces cerradas |
| AR-09 | Los comandos devuelven `Result` o `Result<T>` | ADR-0005 | Igual que AR-08 sobre `ICommand<TResponse>` |
| AR-10 | Cada comando tiene al menos un `IValidator<T>` (opt-out explícito con `[NoValidationRequired("motivo")]`) | Contrato de validación | Igual que AR-08 |
| AR-11 ✎ | Handlers, orchestrators y servicios de dominio no dependen de `ISender`, `IDispatcher`, `IOutboxWriter` ni `IOutboxWriterResolver` | `02` §15, `04`, ORC-2 | Parámetros de constructor + IL |
| AR-12 ✎ | Toda política usada por un endpoint está registrada | R-017 / ADR-0007 | `WebApplicationFactory` + `EndpointDataSource` + `IAuthorizationPolicyProvider` |
| AR-13 ✎ | Ningún módulo referencia SDKs de exportadores (`Azure.Monitor*`, `Sentry*`, `OpenTelemetry.Exporter*`) | R-005 / ADR-0006 | `GetReferencedAssemblies()` |
| AR-14 ✎ | Ningún módulo referencia `Dapper` ni `Acme.Shared.Persistence.Dapper` | R-005 | `GetReferencedAssemblies()` |
| AR-15 | Entidades con `IsDeleted` implementan `ISoftDeletable` y tienen filtro; con columnas de auditoría implementan `IAuditable`; los contextos escribibles llevan los interceptores | R-022 | Modelo EF offline — código en `03` §11.5 (usar `OfflineDbContexts.AllContextTypes()` en lugar de una lista) |

### Nivel 2 – Módulos

| ID | Regla | Hace cumplir | Técnica |
|---|---|---|---|
| AR-16 ✎ | Ningún módulo referencia el ensamblado de otro módulo | Aislamiento, puertos | `GetReferencedAssemblies()` |
| AR-17 ✎ | Los proyectos `Acme.Shared.*` no referencian módulos; los módulos de servicio (Authorization) solo los referencian los hosts | Patrón "solo por puertos" | `GetReferencedAssemblies()` |
| AR-18 ✎ | Cada tabla tiene como máximo un contexto `ReadWrite`, y toda tabla `InsertOnly` tiene un dueño; todo contexto escribible está declarado por su módulo | R-002 | `TableOwnershipValidator` (`03` §8) sobre los contextos descubiertos |
| AR-19 ✎ | Todo proyecto bajo `src/Modules` está en `AcmeModules`, y todo `IWorkerModule` en `AcmeWorkerModules` | Sin módulos sin cubrir | Ficheros en disco y reflexión vs listas |
| AR-20 ✎ | Cada puerto `[ProvidedPort]` tiene exactamente una implementación, y vive en un módulo | Proveedor único | Reflexión |
| AR-21 ✎ | Ningún método `[LoggerMessage]` de un módulo recibe contenido (`byte[]`, `Stream`, `ReadOnlyMemory<byte>`…); los módulos que manejan ficheros no referencian `Newtonsoft.Json` | PII en logs | Reflexión |
| AR-22 | (Opcional) Ningún `appsettings*.json` contiene secretos (`Password=`, `Pwd=`, `AccountKey=`, `SharedAccessKey=`) | Configuración sin secretos | Lectura de ficheros desde `RepositoryRoot` |
| AR-23 | Ningún proyecto de ejecución (`Acme.Api`, `Acme.WorkerHost`, módulos) referencia `Acme.Persistence.Migrations` | R-010 | `GetReferencedAssemblies()` |
| AR-24 | `Acme.Shared.Contracts` no referencia ASP.NET Core ni paquetes de transporte | Contratos sin HTTP | `GetReferencedAssemblies()` |
| AR-25 | Orchestrators no dependen de `ISender`/`IDispatcher`/`IUnitOfWork`/`DbContext` | ORC-1, ORC-2 | Código en `07` §12 |
| AR-26 | Orchestrators solo usan repositorios de entidades de su módulo | ORC-4 | Código en `07` §12 |

### Nivel 3 – Avanzado

| ID | Regla | Hace cumplir | Técnica |
|---|---|---|---|
| AR-27 ✎ | Ningún tipo de módulo depende de `IOutboxStore`, `OutboxDbContext` ni `IIdempotencyStore` (claim/mark/park y reservas son de la infraestructura) | R-012, R-013 | Dependencias firma+IL contra esos tipos |
| AR-28 | `Acme.Shared.Outbox` no referencia `Microsoft.Extensions.Hosting*` ni `Microsoft.AspNetCore*` | ADR-0009/0010 (núcleo re-hospedable) | `GetReferencedAssemblies()` |
| AR-29 | `OutboxProcessor` no depende de `IHostedService`, `BackgroundService`, `IHost`, `WebApplication` | Ídem | Dependencias firma+IL |
| AR-30 | Reglas temporales de migración (p. ej. handlers nuevos sin `ILegacyUnitOfWork`) | `08` §6.3 | §12 |
| AR-31 ✎ | Todo contexto de módulo que mapea `OutboxMessage` (o `ProcessedOperation`) lo declara `InsertOnly` (vía `ApplyOutboxProducer()`) | R-002, R-012 | Modelo EF offline + `GetTableAccess()` (`03` §8) |
| AR-32 ✎ | `MessageType` es único entre todos los `IOutboxMessage` | Despacho por tipo (`04` §6.3) | Reflexión sobre el miembro estático |
| AR-33 | Todo `IReplayableCommand` devuelve `Result<OperationSyncResult>` | R-013, ADR-0012 | Igual que AR-09 |
| AR-34 | Ningún `IOutboxWriter` sin clave registrado; un solo contexto productor por módulo | `04` §5.2 | Tests de registro de `04` §11 (`No_unkeyed_IOutboxWriter_is_registered`, `Registering_two_writing_contexts_for_one_module_throws`) |

Los tests de comportamiento del outbox y la idempotencia (atomicidad del productor, claim concurrente, lease, parking, backoff, re-drive, reservas, hash, replay, purga) están listados en `04` §11 y se ejecutan con el `SqlServerFixture` de §2.2: no se duplican aquí. Al copiarlos, sustituye la librería de mocking que aparezca por los dobles de §3 y la de aserciones por la elegida en §8.

### Correspondencia con el catálogo clásico

El conjunto mínimo con el que suele empezar un proyecto (y lo que le faltaba):

| Regla clásica | Aquí | Cambio |
|---|---|---|
| Capas Domain/Application/Infrastructure/Api por módulo (4 aserciones) | AR-01…AR-04 | Ahora miran también cuerpos de método (IL) y recorren `AcmeModules`, no una lista por clase. |
| Sin Dapper en módulos | AR-14 | Lista de módulos derivada de `AcmeModules`. |
| Sin SDKs de exportadores en módulos | AR-13 | Ídem. |
| Aislamiento del módulo de autorización | AR-17 | Generalizado a todo módulo de servicio y a `Shared.*`. |
| Módulos solo productores de outbox | AR-27 | Con IL. |
| Núcleo de outbox sin hosting (ensamblado + tipo) | AR-28, AR-29 | — |
| Idempotency registrado una vez y antes de Transaction | AR-07 | Lee el registro **real** del host, no una cadena reconstruida en el test. |
| OutboxEnqueue registrado una vez y después de Transaction | AR-07 | Ídem. |
| `IsDeleted` ⇒ `ISoftDeletable`; trío de auditoría ⇒ `IAuditable`; filtro de borrado lógico | AR-15 | Contextos descubiertos por convención. |
| "Guard" de PII en el módulo de ficheros | AR-21 | La versión clásica calculaba violaciones que nunca comprobaba; esta compara parámetros reales. |
| Infraestructura de una capacidad solo en su proyecto | AR-20 | Expresado como proveedor único de un puerto. |
| — | AR-06, AR-08…AR-12, AR-16, AR-18, AR-19, AR-22…AR-26 | Nuevas. |

---

## 11. Reglas con código

### AR-01…AR-05 · Capas por módulo

```csharp
using Acme.ArchitectureTests.Support;

namespace Acme.ArchitectureTests;

/// <summary>Clean Architecture inside each single-project module (R-019). Api → Infrastructure → Application → Domain.</summary>
public sealed class ModuleLayeringTests
{
    private static readonly string[] EfCore = ["Microsoft.EntityFrameworkCore"];
    private static readonly string[] FrameworkForDomain =
        ["Microsoft.AspNetCore", "Microsoft.EntityFrameworkCore", "Acme.Shared.Api", "Acme.Shared.Persistence.EntityFramework"];

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Domain_does_not_depend_on_outer_layers(string module) =>
        AssertNoDependency(module, "Domain", Layers(module, "Application", "Infrastructure", "Api"), "AR-01 (R-019)");

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Application_does_not_depend_on_Infrastructure_or_Api(string module) =>
        AssertNoDependency(module, "Application", Layers(module, "Infrastructure", "Api"), "AR-02 (R-019)");

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Application_does_not_depend_on_EF_Core(string module) =>
        AssertNoDependency(module, "Application", EfCore, "AR-03 (R-003/R-004): use IReadRepository/IRepository/ISqlQueryExecutor ports");

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Infrastructure_does_not_depend_on_Api(string module) =>
        AssertNoDependency(module, "Infrastructure", Layers(module, "Api"), "AR-04 (R-019)");

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Domain_does_not_depend_on_frameworks(string module) =>
        AssertNoDependency(module, "Domain", FrameworkForDomain, "AR-05 (R-019)");

    private static string[] Layers(string module, params string[] layers) =>
        layers.Select(l => $"{module}.{l}").ToArray();

    private static void AssertNoDependency(string module, string layer, string[] forbidden, string rule)
    {
        var types = ModuleAssemblies.TypesOf(ModuleAssemblies.ByName(module));
        var violations = Violations.NamespaceDependencies(types, $"{module}.{layer}", forbidden);

        violations.Should().BeEmpty(Violations.Report($"{rule} in {module}", violations));
    }
}
```

Con `ModuleLayering.AssertCleanArchitecture(assembly, rootNamespace)` como nombre del helper (el que cita `01`), el cuerpo es el de `AssertNoDependency` aplicado a las cuatro direcciones. La theory sobre `ModuleNames` sustituye a "una clase de test por módulo": un módulo nuevo queda cubierto sin escribir nada.

### AR-06 · Endpoints sin persistencia

```csharp
public sealed class EndpointRules
{
    private static readonly Type[] ForbiddenGeneric = [typeof(IRepository<>), typeof(IReadRepository<>)];

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Endpoints_only_dispatch_and_never_touch_persistence(string module)
    {
        var assembly = ModuleAssemblies.ByName(module);

        var violations = ModuleAssemblies.TypesOf(assembly)
            .Where(t => Violations.InNamespace(t, $"{module}.Api"))
            // The module class is the composition seam: it may name its DbContext in IModulePersistence.
            .Where(t => !typeof(IModule).IsAssignableFrom(t))
            .SelectMany(t => TypeDependencies.Of(t).Select(d => (Source: t, Target: d)))
            .Where(x => IsPersistence(x.Target))
            .Select(x => $"  {Violations.Display(x.Source)}\n    -> {x.Target.FullName}")
            .Distinct()
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-06 (R-006): endpoints dispatch through ISender only", violations));
    }

    private static bool IsPersistence(Type t) =>
        typeof(DbContext).IsAssignableFrom(t)
        || t == typeof(IUnitOfWork)
        || (t.IsGenericType && ForbiddenGeneric.Contains(t.GetGenericTypeDefinition()));
}
```

### AR-08 · Exactamente un handler por petición

```csharp
public sealed class HandlerRules
{
    [Fact]
    public void Every_request_has_exactly_one_handler()
    {
        var types = ModuleAssemblies.AllTypes().Where(t => t is { IsAbstract: false, IsInterface: false }).ToList();

        var requests = types
            .Where(t => !t.IsGenericTypeDefinition)
            .Select(t => (Type: t, Response: RequestResponse(t)))
            .Where(x => x.Response is not null)
            .ToList();

        var handlersByRequest = types
            .SelectMany(t => t.GetInterfaces()
                .Where(i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IRequestHandler<,>))
                .Select(i => (Request: i.GetGenericArguments()[0], Handler: t)))
            .GroupBy(x => x.Request)
            .ToDictionary(g => g.Key, g => g.Select(x => x.Handler).Distinct().ToList());

        var violations = requests
            .Select(r => (r.Type, Handlers: handlersByRequest.GetValueOrDefault(r.Type) ?? []))
            .Where(x => x.Handlers.Count != 1)
            .Select(x => x.Handlers.Count == 0
                ? $"  {x.Type.FullName}: no handler"
                : $"  {x.Type.FullName}: {x.Handlers.Count} handlers ({string.Join(", ", x.Handlers.Select(h => h.Name))})")
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-08: each request needs exactly one handler", violations));
    }

    /// <summary>TResponse when <paramref name="type"/> implements IRequest{TResponse}; otherwise null.</summary>
    internal static Type? RequestResponse(Type type) =>
        type.GetInterfaces()
            .FirstOrDefault(i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IRequest<>))
            ?.GetGenericArguments()[0];
}
```

AR-09 y AR-10 reutilizan `requests` filtrando por `typeof(IBaseCommand).IsAssignableFrom(t)` (marcador de comando de `02`): AR-09 comprueba que `Response` es `Result` o `Result<>`; AR-10, que existe algún tipo que implemente `IValidator<>` cerrado sobre el comando, salvo que lleve `[NoValidationRequired]`.

### AR-11 · Nadie despacha ni escribe outbox a mano desde la lógica

```csharp
public sealed class DispatchRules
{
    private static readonly Type[] Forbidden =
        [typeof(ISender), typeof(IDispatcher), typeof(IOutboxWriter), typeof(IOutboxWriterResolver)];

    [Fact]
    public void Handlers_orchestrators_and_domain_services_never_dispatch_or_write_the_outbox()
    {
        var violations = ModuleAssemblies.AllTypes()
            .Where(IsApplicationLogic)
            .SelectMany(t => TypeDependencies.Of(t).Where(Forbidden.Contains).Select(d => $"  {Violations.Display(t)} -> {d.Name}"))
            .Distinct()
            .ToList();

        violations.Should().BeEmpty(Violations.Report(
            "AR-11: a handler never dispatches another request (use an orchestrator, 07) and declares outbox intents " +
            "instead of writing them (04)", violations));
    }

    private static bool IsApplicationLogic(Type t) =>
        t is { IsClass: true, IsAbstract: false }
        && (ImplementsOpen(t, typeof(IRequestHandler<,>))
            || t.Name.EndsWith("Orchestrator", StringComparison.Ordinal)
            || (t.Namespace?.Contains(".Domain", StringComparison.Ordinal) ?? false));

    private static bool ImplementsOpen(Type t, Type open) =>
        t.GetInterfaces().Any(i => i.IsGenericType && i.GetGenericTypeDefinition() == open);
}
```

### AR-12 · Toda política usada está registrada

```csharp
public sealed class AuthorizationPolicyRules
{
    [Fact]
    public async Task Every_policy_required_by_an_endpoint_is_registered()
    {
        await using var host = new PolicyProbeFactory();
        var endpoints = host.Services.GetRequiredService<EndpointDataSource>().Endpoints;
        var provider = host.Services.GetRequiredService<IAuthorizationPolicyProvider>();

        var policyNames = endpoints
            .SelectMany(e => e.Metadata.GetOrderedMetadata<IAuthorizeData>())
            .Select(a => a.Policy)
            .OfType<string>()
            .Distinct()
            .ToList();

        var missing = new List<string>();
        foreach (var name in policyNames)
        {
            if (await provider.GetPolicyAsync(name) is null) missing.Add($"  {name}");
        }

        policyNames.Should().NotBeEmpty("the probe must see the module endpoints");
        missing.Should().BeEmpty(Violations.Report("AR-12: endpoints require unregistered policies", missing));
    }

    /// <summary>Boots the real host without a database: only the endpoint table and DI are inspected.</summary>
    private sealed class PolicyProbeFactory : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Testing");
            builder.UseSetting("ConnectionStrings:Default", "Server=unused;Database=unused;TrustServerCertificate=True");
            builder.UseSetting("Authentication:Authority", "https://login.example.test/");
            builder.UseSetting("Authentication:Audience", "api://acme-tests");
            builder.UseSetting("FileStorage:StorageRoot", Path.GetTempPath());
            // Startup validators that need the database (table ownership against a live DB) are skipped here.
            builder.ConfigureTestServices(s => s.RemoveAll<IHostedService>());
        }
    }
}
```

### AR-13 / AR-14 · Paquetes prohibidos en módulos

```csharp
public sealed class ModulePackageRules
{
    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Modules_do_not_reference_Dapper(string module) =>
        AssertNoReference(module, n => n is "Dapper" or "Acme.Shared.Persistence.Dapper",
            "AR-14 (R-005): raw SQL only through ISql*Executor ports; Dapper is wired by the composition root");

    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void Modules_do_not_reference_telemetry_exporters(string module) =>
        AssertNoReference(module,
            n => n.StartsWith("Azure.Monitor", StringComparison.Ordinal)
                 || n.StartsWith("Sentry", StringComparison.Ordinal)
                 || n.StartsWith("OpenTelemetry.Exporter", StringComparison.Ordinal),
            "AR-13 (R-005/ADR-0006): modules use IAppLogger/ITracer/IMetrics; exporters live in the composition layer");

    internal static void AssertNoReference(string module, Func<string, bool> isForbidden, string rule)
    {
        // GetReferencedAssemblies sees dependencies used only inside method bodies (extension methods).
        // The compiler emits a reference only for assemblies whose types are actually used: a package
        // referenced in the csproj but never used will not show up (that is fine: it has no effect).
        var violations = ModuleAssemblies.ByName(module).GetReferencedAssemblies()
            .Select(a => a.Name!)
            .Where(isForbidden)
            .Select(n => $"  {module} -> {n}")
            .ToList();

        violations.Should().BeEmpty(Violations.Report(rule, violations));
    }
}
```

### AR-16 / AR-17 · Aislamiento entre módulos y con los proyectos compartidos

```csharp
public sealed class ModuleIsolationRules
{
    [Theory, MemberData(nameof(ModuleAssemblies.ModuleNames), MemberType = typeof(ModuleAssemblies))]
    public void A_module_never_references_another_module(string module) =>
        ModulePackageRules.AssertNoReference(module,
            n => n != module && ModuleAssemblies.Names.Contains(n),
            "AR-16: modules talk only through ports in Acme.Shared.Contracts or through the outbox");

    [Fact]
    public void Shared_projects_never_reference_modules()
    {
        var shared = AppDomain.CurrentDomain.GetAssemblies()
            .Where(a => a.GetName().Name!.StartsWith("Acme.Shared.", StringComparison.Ordinal))
            .ToList();

        shared.Should().NotBeEmpty();

        var violations = shared
            .SelectMany(a => a.GetReferencedAssemblies()
                .Where(r => r.Name!.StartsWith(ModuleAssemblies.ModulesRootNamespace, StringComparison.Ordinal))
                .Select(r => $"  {a.GetName().Name} -> {r.Name}"))
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-17: shared layers do not know the business modules", violations));
    }
}
```

Para que `AppDomain.CurrentDomain.GetAssemblies()` contenga los `Acme.Shared.*`, el test fuerza su carga referenciando un tipo de cada uno (por ejemplo, una propiedad estática `SharedAssemblies` con `typeof(IModule).Assembly`, `typeof(ISender).Assembly`, …), o recorre los `.dll` `Acme.Shared.*` de `AppContext.BaseDirectory` con `Assembly.LoadFrom`.

### AR-18 · Un escritor por tabla (R-002)

```csharp
public sealed class TableOwnershipRules
{
    [Fact]
    public void Each_table_has_at_most_one_writing_context_across_all_hosts()
    {
        var contexts = OfflineDbContexts.AllContextTypes().Select(OfflineDbContexts.Create).ToList();
        try
        {
            // Same validator the hosts run at startup (03 §8), but with the contexts of EVERY host, so the
            // InsertOnly-needs-an-owner check is meaningful (the worker owns the outbox, the API only inserts).
            var violations = TableOwnershipValidator.FindViolations(contexts, requireInsertOnlyOwner: true);

            violations.Should().BeEmpty(Violations.Report("AR-18 (R-002): one writer per table", violations));
        }
        finally
        {
            contexts.ForEach(c => c.Dispose());
        }
    }

    [Fact]
    public void Every_writable_module_context_is_declared_by_its_module()
    {
        var declared = AcmeModules.All.OfType<IModulePersistence>()
            .SelectMany(m => m.WritableDbContexts.Concat(m.ReadOnlyDbContexts))
            .ToHashSet();

        // Contexts of routed modules must be declared. Service modules (Authorization) register their read-only
        // context themselves (05 §11.4) and are exempt.
        var undeclared = OfflineDbContexts.AllContextTypes()
            .Where(t => AcmeModules.All.Any(m => m.GetType().Assembly == t.Assembly))
            .Where(t => !declared.Contains(t))
            .Select(t => $"  {t.FullName}")
            .ToList();

        undeclared.Should().BeEmpty(Violations.Report(
            "AR-18: a module DbContext not listed in IModulePersistence escapes host wiring and ownership checks", undeclared));
    }
}
```

### AR-19 · Todo módulo en disco está en `AcmeModules`

```csharp
public sealed class ModuleListRules
{
    [Fact]
    public void Every_module_project_on_disk_is_registered_in_AcmeModules()
    {
        var modulesFolder = Path.Combine(RepositoryRoot.Find(), "src", "Modules");

        var onDisk = Directory
            .EnumerateFiles(modulesFolder, "Acme.Modules.*.csproj", SearchOption.AllDirectories)
            .Select(Path.GetFileNameWithoutExtension)
            .OfType<string>()
            .ToHashSet(StringComparer.Ordinal);

        var missing = onDisk.Except(ModuleAssemblies.Names).Order().Select(n => $"  {n}").ToList();

        missing.Should().BeEmpty(Violations.Report(
            "AR-19: add these modules to AcmeModules.All (and Acme.Api.csproj); otherwise the API does not compose them " +
            "and no architecture rule covers them", missing));
    }

    [Fact]
    public void Every_worker_module_is_registered_in_AcmeWorkerModules()
    {
        var listed = AcmeWorkerModules.All.Select(m => m.GetType()).ToHashSet();

        var missing = ModuleAssemblies.AllTypes()
            .Where(t => t is { IsClass: true, IsAbstract: false } && typeof(IWorkerModule).IsAssignableFrom(t))
            .Where(t => !listed.Contains(t))
            .Select(t => $"  {t.FullName}")
            .ToList();

        missing.Should().BeEmpty(Violations.Report(
            "AR-19: these IWorkerModule implementations are not in AcmeWorkerModules.All: their outbox messages would be parked " +
            "as 'no handler registered'", missing));
    }
}
```

### AR-20 · Proveedor único por puerto

```csharp
public sealed class PortRules
{
    [Fact]
    public void Every_provided_port_has_exactly_one_implementation_in_a_module()
    {
        var ports = typeof(ProvidedPortAttribute).Assembly.GetTypes()
            .Where(t => t.IsInterface && t.IsDefined(typeof(ProvidedPortAttribute), inherit: false))
            .ToList();

        ports.Should().NotBeEmpty();

        var implementations = ModuleAssemblies.AllTypes()
            .Where(t => t is { IsClass: true, IsAbstract: false })
            .SelectMany(t => t.GetInterfaces().Where(ports.Contains).Select(p => (Port: p, Impl: t)))
            .GroupBy(x => x.Port)
            .ToDictionary(g => g.Key, g => g.Select(x => x.Impl).ToList());

        var violations = ports
            .Select(p => (Port: p, Impls: implementations.GetValueOrDefault(p) ?? []))
            .Where(x => x.Impls.Count != 1)
            .Select(x => $"  {x.Port.Name}: {x.Impls.Count} implementations ({string.Join(", ", x.Impls.Select(i => i.FullName))})")
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-20: a provided port has exactly one provider module", violations));
    }
}
```

### AR-21 · Sin contenido en los logs

```csharp
public sealed class LoggingRules
{
    private static readonly Type[] PayloadTypes =
        [typeof(byte[]), typeof(Stream), typeof(ReadOnlyMemory<byte>), typeof(Memory<byte>), typeof(ArraySegment<byte>)];

    [Fact]
    public void Source_generated_log_methods_never_take_payload_content()
    {
        const BindingFlags all = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;

        var violations =
            (from type in ModuleAssemblies.AllTypes()
             from method in type.GetMethods(all)
             where method.IsDefined(typeof(LoggerMessageAttribute), inherit: false)
             from parameter in method.GetParameters()
             where PayloadTypes.Any(p => p.IsAssignableFrom(parameter.ParameterType))
             select $"  {type.FullName}.{method.Name}({parameter.Name}: {parameter.ParameterType.Name})")
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-21: log scalars (path, length, id), never content", violations));
    }

    [Theory]
    [InlineData("Acme.Modules.FileStorage")]
    [InlineData("Acme.Modules.DocumentArchive")]
    public void Modules_that_handle_files_do_not_reference_Newtonsoft(string module) =>
        ModulePackageRules.AssertNoReference(module, n => n == "Newtonsoft.Json",
            "AR-21: no JsonConvert.SerializeObject on payloads in modules that handle file content");
}
```

Para que la primera regla tenga sentido, los módulos registran logs **solo** con métodos `[LoggerMessage]` (o con los puertos de observabilidad de `01`), nunca con `logger.LogInformation("{@Payload}", obj)`. Si quieres forzarlo, añade una regla con `TypeDependencies` que prohíba `Microsoft.Extensions.Logging.LoggerExtensions` en esos módulos.

### AR-27 · Los módulos no tocan la infraestructura del outbox ni de la idempotencia

```csharp
public sealed class OutboxBoundaryRules
{
    private static readonly Type[] InfrastructureOnly = [typeof(IOutboxStore), typeof(OutboxDbContext), typeof(IIdempotencyStore)];

    [Fact]
    public void Modules_only_produce_outbox_intents_and_never_touch_the_worker_or_idempotency_infrastructure()
    {
        var violations = ModuleAssemblies.AllTypes()
            .SelectMany(t => TypeDependencies.Of(t).Where(InfrastructureOnly.Contains)
                .Select(d => $"  {Violations.Display(t)} -> {d.Name}"))
            .Distinct()
            .ToList();

        violations.Should().BeEmpty(Violations.Report(
            "AR-27 (R-012/R-013): modules declare intents; the pipeline enqueues and the worker processes", violations));
    }
}
```

### AR-31 / AR-32 · Productores `InsertOnly` y `MessageType` único

```csharp
public sealed class OutboxModelRules
{
    private static readonly string[] ProducerTables = [nameof(OutboxMessage), nameof(ProcessedOperation)];

    [Fact]
    public void Every_module_context_that_maps_the_outbox_declares_it_InsertOnly()
    {
        var violations = new List<string>();
        foreach (var contextType in OfflineDbContexts.AllContextTypes().Where(t => ModuleAssemblies.ModuleOf(t) is not null))
        {
            using var context = OfflineDbContexts.Create(contextType);
            violations.AddRange(context.Model.GetEntityTypes()
                .Where(e => ProducerTables.Contains(e.ClrType.Name))
                .Where(e => e.GetTableAccess() != TableAccess.InsertOnly)
                .Select(e => $"  {contextType.Name} -> {e.ClrType.Name} is {e.GetTableAccess()}"));
        }

        violations.Should().BeEmpty(Violations.Report(
            "AR-31: producers only INSERT outbox rows; the worker's OutboxDbContext is the single ReadWrite owner " +
            "(use modelBuilder.ApplyOutboxProducer())", violations));
    }

    [Fact]
    public void Outbox_message_types_are_unique()
    {
        var messageTypes = ModuleAssemblies.AllTypes()
            .Where(t => t is { IsAbstract: false, IsInterface: false } && typeof(IOutboxMessage).IsAssignableFrom(t))
            .Select(t => (Type: t, Name: (string)t.GetProperty(nameof(IOutboxMessage.MessageType),
                BindingFlags.Public | BindingFlags.Static)!.GetValue(null)!))
            .ToList();

        var duplicates = messageTypes
            .GroupBy(x => x.Name, StringComparer.Ordinal)
            .Where(g => g.Count() > 1)
            .Select(g => $"  '{g.Key}': {string.Join(", ", g.Select(x => x.Type.FullName))}")
            .ToList();

        duplicates.Should().BeEmpty(Violations.Report(
            "AR-32: the worker dispatches by MessageType; two messages with the same name would go to the wrong handler",
            duplicates));
    }
}
```

`IOutboxMessage.MessageType` es un miembro `static abstract` (`04` §4): la reflexión lo lee como propiedad estática del tipo concreto.

---


## 12. Reglas temporales

Durante una migración incremental (`08-adopcion-y-migracion.md`) hacen falta reglas que **solo** valen mientras convive código viejo. Se escriben igual que las demás, con dos diferencias: el mensaje dice cuándo se borra la regla y hay una lista de excepciones que solo puede encoger.

```csharp
/// <summary>
/// TEMPORARY (remove when the last legacy service is migrated, see 08 §6.3): new handlers must not depend on the
/// legacy unit of work or on legacy services that save on their own.
/// </summary>
public sealed class LegacyBoundaryRules
{
    private static readonly string[] ForbiddenTypeNames = ["ILegacyUnitOfWork"];

    /// <summary>Known offenders being migrated. This list may only shrink; a new entry needs an ADR or decision-log entry.</summary>
    private static readonly HashSet<string> Allowed =
    [
        "Acme.Modules.Orders.Application.Commands.ImportLegacyOrders.ImportLegacyOrdersHandler",
    ];

    [Fact]
    public void New_handlers_do_not_use_legacy_saving_services()
    {
        var violations = ModuleAssemblies.AllTypes()
            .Where(t => t.GetInterfaces().Any(i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IRequestHandler<,>)))
            .Where(t => !Allowed.Contains(t.FullName!))
            .SelectMany(t => TypeDependencies.Of(t)
                .Where(d => ForbiddenTypeNames.Contains(d.Name) || d.IsDefined(typeof(LegacySavesChangesAttribute), false))
                .Select(d => $"  {t.FullName} -> {d.FullName}"))
            .ToList();

        violations.Should().BeEmpty(Violations.Report("AR-30 (temporary): migrate the logic to an orchestrator (07)", violations));
    }

    [Fact]
    public void The_allow_list_only_contains_types_that_still_exist() =>
        Allowed.Where(name => ModuleAssemblies.AllTypes().All(t => t.FullName != name))
            .Should().BeEmpty("remove migrated handlers from the allow-list so it keeps shrinking");
}
```

`LegacySavesChangesAttribute` es un atributo vacío con el que se marcan los servicios viejos que llaman a `SaveChanges` por su cuenta.

---

## 13. Opcional: cambios guiados por especificación

Encaja bien con esta arquitectura (un cambio = una rebanada de un módulo) y con agentes de IA, pero no es obligatorio. La forma estilo OpenSpec:

```
openspec/
├── specs/<capacidad>/spec.md                   verdad actual, una carpeta por capacidad
└── changes/
    ├── <id-del-cambio>/                         cambio en curso
    │   ├── proposal.md                          ## Por qué · ## Qué cambia · ## Capacidades (añadidas/modificadas) · ## Impacto
    │   ├── design.md                            "Decisión N — título": contexto, opciones, **Elegida:**, consecuencias
    │   ├── tasks.md                             "## 1. Área" / "- [ ] 1.1 …" … termina con "Verificar" y "Seguimientos"
    │   └── specs/<capacidad>/spec.md            DELTA: "## ADDED Requirements" / "## MODIFIED Requirements"
    └── archive/AAAA-MM-DD-<id-del-cambio>/      al cerrar, el delta se fusiona en specs/
```

Formato de requisito:

```markdown
### Requirement: Placed orders are persisted atomically
The system SHALL persist an order and all its lines in a single transaction (ADR-0005).

#### Scenario: A business failure persists nothing
- **WHEN** a command fails with a business error after modifying tracked entities
- **THEN** no change is written to the database
- **AND** the response is a ProblemDetails with the mapped status code
```

Flujo: proponer (proposal + design + tasks + delta de spec, sin código) → revisar → implementar marcando tareas → revisión de código contra las reglas de este fichero → verificar (`dotnet build` sin avisos, `dotnet test`, validación estricta de la spec) → archivar (fusionar el delta en `specs/`) → retrospectiva.

Bloque "Verificar" reutilizable en `tasks.md`:

```markdown
## N. Verificar
- [ ] N.1 `dotnet build` → 0 avisos / 0 errores.
- [ ] N.2 `dotnet test` → verde, incluidos los tests de arquitectura.
- [ ] N.3 Validación estricta de la spec del cambio → válida.
- [ ] N.4 Los escenarios del delta tienen un test que los nombra.
```

Patrón útil: **rebanadas de superficie primero**. Publica rutas, modelos de petición y validadores con handlers que devuelven `Error.NotImplemented` (501) para fijar el contrato; el comportamiento llega en un cambio posterior con su evidencia de equivalencia.

Disciplina: marca las tareas al completarlas (un `tasks.md` archivado sin ninguna casilla marcada no sirve como historial), y al archivar **actualiza** los requisitos que el cambio deja obsoletos en lugar de dejar dos requisitos contradictorios en la misma spec.

---

## Checklist de implementación

- [ ] Proyectos de test según §1 (xUnit v3, `OutputType Exe`), versiones en `Directory.Packages.props`.
- [ ] Una librería de aserciones elegida y registrada (AwesomeAssertions o Shouldly); FluentAssertions 8+ solo con licencia.
- [ ] `tests/Acme.Testing` con `InMemoryRepository<T>`, `FakeUnitOfWork`, `FakeClock`, `FakeCurrentUser`, `FakeIdentityResolver`, `FakeUserPermissionsQuery`, `StubHttpMessageHandler`.
- [ ] Ningún test usa EF InMemory; transacciones/outbox/idempotencia contra SQL Server en contenedor.
- [ ] `SqlServerFixture` con migraciones reales aplicadas una vez y Respawn al inicio de cada test que escribe.
- [ ] `AcmeApiFactory` como colección: configuración por `UseSetting`, esquema de autenticación de test, puertos de identidad/permisos sustituidos.
- [ ] Tests HTTP de 401, 403, 400 con diccionario `errors`, éxito persistido, fallo de negocio sin commit, eco de correlación, documento OpenAPI.
- [ ] Smoke tests sin referencias a la solución, saltados sin `SMOKE_TARGET_BASE_URL`, ejecutados tras cada despliegue.
- [ ] `Acme.ArchitectureTests` con `ModuleAssemblies` (desde `AcmeModules`), `TypeDependencies` + `IlReader`, `Violations`, `OfflineDbContexts`, `RepositoryRoot`.
- [ ] Reglas del nivel adoptado activas (§10); ninguna lista de módulos escrita a mano en los tests (todo sale de `AcmeModules`).
- [ ] AR-07 lee el registro real (`AddAcmeApi`); AR-18 usa los contextos de todos los hosts.
- [ ] Reglas temporales con lista de excepciones que solo encoge y test que la vigila.
- [ ] Nombres de test en frases snake_case; mensajes de aserción con el ID de la regla.

## Errores a evitar

- **EF InMemory para probar transacciones o el pipeline**: no hay transacciones ni restricciones; el test pasa sin probar nada.
- **Degradar a SQLite en silencio cuando no hay Docker/LocalDB**: el test de concurrencia "pasa" sin `UPDLOCK/READPAST`. Si falta el motor, falla o sáltate de forma explícita.
- **Tests de orden del pipeline que reconstruyen la cadena** en el propio test: siguen en verde aunque alguien reordene el host. Lee el registro real.
- **Listas literales de módulos en cada test de arquitectura**: se quedan cortas en cuanto se añade un módulo y la regla deja de cubrirlo sin avisar. Deriva todo de `AcmeModules` y compara la lista con el disco.
- **Reglas de capas que solo miran firmas**: una dependencia usada solo dentro de un método (extensión de EF, `new SqlConnection`) pasa. Inspecciona el IL.
- **Tests de arquitectura vacíos**: calcular una lista de violaciones y no comprobarla, o un "test" que solo comprueba que el ensamblado tiene tipos. Cada test debe poder fallar; compruébalo rompiendo la regla a propósito una vez.
- **Un helper de reflexión copiado en cada clase de test**: se desincronizan. Un único `TypeDependencies`.
- **`ConfigureAppConfiguration` en la factoría para valores que lee el validador de arranque**: se aplica tarde. Usa `UseSetting`.
- **Sustituir el proveedor de EF quitando solo `DbContextOptions<T>`**: queda `IDbContextOptionsConfiguration<T>` y EF lanza al primer acceso.
- **Reutilizar configuraciones con `ExcludeFromMigrations()` para crear el esquema de test con `EnsureCreated()`**: esas tablas no se crean.
- **Estado compartido entre tests de integración** sin limpiar: el orden de ejecución cambia el resultado. Respawn al principio de cada test.
- **Tests de integración que validan tokens contra el proveedor OIDC real**: lentos, frágiles y con credenciales. Esquema de autenticación de test.
- **Mezclar librerías de aserción indefinidamente** o añadir FluentAssertions 8+ a un producto comercial sin licencia.
- **`Thread.Sleep`/`Task.Delay` reales para esperar a un worker**: usa `FakeClock`/`FakeTimeProvider` y ejecuta un ciclo del procesador directamente.
- **Specs que contradicen el código tras varios cambios** (requisitos "inerte"/"sin autenticación" que siguen ahí cuando ya se aplica) y `tasks.md` archivados sin marcar: el historial deja de servir. Actualiza al archivar.
