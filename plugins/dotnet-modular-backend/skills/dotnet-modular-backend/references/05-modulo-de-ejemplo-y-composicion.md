# 05 · Módulo de ejemplo de punta a punta y composición de hosts

Muestra **un módulo completo** (`Orders`) desde la entidad hasta el endpoint, **los módulos de servicio compartido** (`FileStorage` y `Authorization`) y **cómo se componen los hosts** (`Acme.Api`, `Acme.WorkerHost`, `Acme.AppHost`, `Acme.ServiceDefaults`). Es la plantilla que se copia para cada módulo nuevo.

Léelo cuando vayas a crear el primer módulo, cuando añadas uno, o cuando toques `Program.cs`. Cada pieza compartida se define en su fichero: `IModule`, contrato HTTP, errores y observabilidad en `01-arquitectura-y-modulos.md`; dispatcher, behaviors y validación en `02-dispatcher-y-pipeline.md`; repositorios, UoW, contextos y migraciones en `03-persistencia-y-unit-of-work.md`; outbox en `04-outbox-e-idempotencia.md`; orchestrators en `07-orchestrators.md`. Aquí se ve **cómo encajan**.

## Contenido

1. [Piezas y niveles de adopción](#1-piezas-y-niveles-de-adopción)
2. [Composición: `IModule`, `IModulePersistence`, `IWorkerModule`, `AcmeModules`](#2-composición)
3. [Módulo `Orders`: árbol y csproj](#3-módulo-orders-árbol-y-csproj)
4. [Domain](#4-domain)
5. [Application: comandos](#5-application-comandos)
6. [Application: queries y specifications](#6-application-queries-y-specifications)
7. [Infrastructure: DbContext, configuración y registro](#7-infrastructure)
8. [Api: endpoints, versionado, OpenAPI y políticas](#8-api)
9. [Recorrido de una petición](#9-recorrido-de-una-petición)
10. [Servicio compartido `FileStorage`: puerto + adaptador](#10-filestorage)
11. [Servicio compartido `Authorization`: puertos + contexto de solo lectura](#11-authorization)
12. [`Acme.Api`: `Program.cs` y `ApiServiceRegistration`](#12-acmeapi)
13. [`Acme.WorkerHost/Program.cs`](#13-acmeworkerhost)
14. [`Acme.AppHost` y `Acme.ServiceDefaults`](#14-apphost-y-servicedefaults)
15. [Configuración sin secretos y validación al arrancar](#15-configuración)
16. [Cómo añadir un módulo nuevo](#16-cómo-añadir-un-módulo-nuevo)
17. [Checklist de implementación](#checklist-de-implementación)
18. [Errores a evitar](#errores-a-evitar)

---

## 1. Piezas y niveles de adopción

| Pieza | Nivel | Notas |
|---|---|---|
| Un proyecto por módulo con carpetas `Domain/Application/Infrastructure/Api` | 1 – Base | Capas separadas por namespace y vigiladas por tests (R-019, `06-testing-y-reglas-de-arquitectura.md`). |
| Endpoints Minimal API que solo proyectan, despachan (`ISender`) y mapean `Result` | 1 – Base | R-006, R-007. |
| Versionado por segmento de URL y un documento OpenAPI por módulo | 1 – Base | ADR-0004. |
| `AcmeModules.All`: **una sola** lista de módulos para la API y los tests | 1 – Base | Sin listas duplicadas que se desincronizan. |
| Registro de la API en `ApiServiceRegistration.AddAcmeApi(...)` | 1 – Base | Los tests leen el `IServiceCollection` real (AR-07 en `06`). |
| Un `DbContext` por módulo que escribe, esquema SQL propio | 2 – Módulos | R-002 un escritor por tabla. |
| Puertos de módulos compartidos en `Acme.Shared.Contracts.Ports` | 2 – Módulos | Ningún módulo referencia el ensamblado de otro. |
| `Acme.WorkerHost` + `IWorkerModule` + productor de outbox | 3 – Avanzado | `04-outbox-e-idempotencia.md`. |

En Nivel 1 sin módulos aplica igual la forma de `Orders` en una carpeta; pasar a Nivel 2 es mover carpetas a proyectos, no reescribir.

---

## 2. Composición

### 2.1 `IModule`

Definido en `01-arquitectura-y-modulos.md` §10.1 (`Acme.Shared.Api`). Resumen:

```csharp
public interface IModule
{
    string Name { get; }
    string OpenApiGroupName => Name;
    bool IncludeInOpenApi => true;
    IServiceCollection RegisterServices(IServiceCollection services);
    void MapEndpoints(IEndpointRouteBuilder endpoints);
}
```

`RegisterServices` no recibe `IConfiguration`: la configuración se lee de forma diferida desde el `IServiceProvider` (`AddDbContext((sp, o) => ...)`, `BindConfiguration`). Así el registro no depende de cuándo se construye la configuración y los tests pueden sobrescribirla.

### 2.2 `IModulePersistence` (en `Acme.Shared.Api`, junto a `IModule`) — Nivel 2

`03-persistencia-y-unit-of-work.md` y `04-outbox-e-idempotencia.md` reparten el registro: el módulo registra su contexto (`AddWritableDbContext<T>`) y **el host** registra repositorios/UoW (`AddEfPersistence<T>`), ejecutores SQL con Dapper (`AddSqlExecutors<T>`, para que Dapper nunca entre en un módulo, R-005) y el productor de outbox (`AddOutboxProducer<T>(moduleAssembly, module)`). Para que el host no tenga varias líneas por módulo que alguien olvida al añadir uno, cada módulo **declara** sus contextos como datos y el host deriva el cableado:

```csharp
namespace Acme.Shared.Api;

/// <summary>
/// Data-only declaration of the DbContexts a module registers. The API host derives the host-owned wiring from
/// it (repositories, units of work, raw-SQL executors, outbox producer) and the architecture tests use it.
/// </summary>
public interface IModulePersistence
{
    /// <summary>Contexts this module WRITES (registered by the module with AddWritableDbContext).</summary>
    IReadOnlyList<Type> WritableDbContexts { get; }

    /// <summary>Read-only contexts (ReadOnlyDbContext) over tables the module does not own.</summary>
    IReadOnlyList<Type> ReadOnlyDbContexts => [];

    /// <summary>Contexts that need ISqlQueryExecutor/ISqlCommandExecutor (Dapper, host-wired).</summary>
    IReadOnlyList<Type> SqlExecutorContexts => [];

    /// <summary>The writable context that enlists this module's outbox messages (at most one, 04 §5.2).
    /// It must call modelBuilder.ApplyOutboxProducer().</summary>
    Type? OutboxProducerContext => null;
}
```

### 2.3 `IWorkerModule` (en `Acme.Shared.Application`) — Nivel 3

```csharp
namespace Acme.Shared.Application.Composition;

/// <summary>Modules that contribute outbox message handlers or background work to Acme.WorkerHost.</summary>
public interface IWorkerModule
{
    IServiceCollection RegisterWorkerServices(IServiceCollection services);
}
```

### 2.4 `AcmeModules` (en `Acme.Api`) y `AcmeWorkerModules` (en `Acme.WorkerHost`)

`AcmeModules.All` es **la** lista de módulos de la API (`01` §13.2): `AddAcmeApi` la recorre para registrar y `Program.cs` la recorre para mapear endpoints. Los tests de arquitectura derivan de ella los ensamblados de módulo; no hay una segunda lista a mano. El worker no referencia `Acme.Api`, así que tiene su propia lista **solo de `IWorkerModule`**; AR-19 (`06`) comprueba que las dos están completas.

```csharp
using System.Reflection;
using Acme.Modules.Authorization.Infrastructure;
using Acme.Modules.DocumentArchive.Api;
using Acme.Modules.FileStorage.Api;
using Acme.Modules.Orders.Api;
using Acme.Shared.Api;

namespace Acme.Api;

/// <summary>Single source of truth for the modules composed into the API. Adding a module = one line.</summary>
public static class AcmeModules
{
    /// <summary>Routed modules, in registration order: shared services first, then flows.</summary>
    public static readonly IReadOnlyList<IModule> All =
    [
        new FileStorageModule(),
        new OrdersModule(),
        new DocumentArchiveModule(),
    ];

    /// <summary>Shared-service modules wired directly (no IModule, no routes): Authorization (§11).</summary>
    public static readonly IReadOnlyList<Assembly> ServiceModuleAssemblies =
    [
        typeof(AuthorizationInfrastructureExtensions).Assembly,
    ];

    /// <summary>Every module assembly of the solution: what the architecture tests iterate.</summary>
    public static IReadOnlyList<Assembly> Assemblies { get; } =
        All.Select(m => m.GetType().Assembly).Concat(ServiceModuleAssemblies).Distinct().ToArray();
}
```

```csharp
using System.Reflection;
using Acme.Shared.Api;
using Acme.Shared.Outbox;
using Acme.Shared.Persistence.Dapper;
using Acme.Shared.Persistence.EntityFramework;

namespace Acme.Api;

public static class ModulePersistenceRegistration
{
    /// <summary>
    /// Host-owned persistence wiring derived from the modules' IModulePersistence declarations: repositories + unit of
    /// work per writable context (03 §7), read repositories per read-only context, Dapper executors (03 §12) and the
    /// keyed outbox producer (04 §5.2). Call AFTER every module's RegisterServices (contexts must already be registered).
    /// </summary>
    public static IServiceCollection AddModulePersistence(this IServiceCollection services, IEnumerable<IModule> modules)
    {
        foreach (var module in modules)
        {
            if (module is not IModulePersistence persistence) continue;

            foreach (var context in persistence.WritableDbContexts)
                InvokeGeneric(typeof(EfPersistenceServiceCollectionExtensions), "AddEfPersistence", context, services);

            foreach (var context in persistence.ReadOnlyDbContexts)
                InvokeGeneric(typeof(EfPersistenceServiceCollectionExtensions), "AddReadOnlyPersistence", context, services);

            foreach (var context in persistence.SqlExecutorContexts)
                InvokeGeneric(typeof(SqlExecutorServiceCollectionExtensions), "AddSqlExecutors", context, services);

            if (persistence.OutboxProducerContext is { } producer)
                InvokeGeneric(typeof(OutboxProducerServiceCollectionExtensions), "AddOutboxProducer", producer,
                    services, module.GetType().Assembly, module.Name);
        }

        return services;
    }

    private static void InvokeGeneric(Type extensions, string method, Type context, IServiceCollection services, params object[] extra)
    {
        object[] arguments = [services, .. extra];
        extensions.GetMethods(BindingFlags.Public | BindingFlags.Static)
            .Single(m => m.Name == method && m.IsGenericMethodDefinition && m.GetParameters().Length == arguments.Length)
            .MakeGenericMethod(context)
            .Invoke(null, arguments);
    }
}
```

La reflexión queda en un único sitio de composición y falla al arrancar (excepción de `Single`) si alguien cambia la firma de una de esas extensiones. Si prefieres no usar reflexión, la alternativa equivalente es que el módulo exponga un delegado `Action<IServiceCollection> RegisterHostPersistence` que el host invoque; lo que no vale es volver a una línea manual por módulo en `Program.cs`.

```csharp
namespace Acme.WorkerHost;

/// <summary>Modules that run work in the worker. AR-19 checks no IWorkerModule implementation is missing.</summary>
public static class AcmeWorkerModules
{
    public static readonly IReadOnlyList<IWorkerModule> All =
    [
        new DocumentArchiveModule(),
    ];
}
```

**Por qué listas explícitas y no escanear ensamblados en runtime:** el escaneo depende de qué DLL hay en `bin/` (cambia entre publicar, tests y contenedor) y esconde el orden. Las listas son legibles y AR-19 las compara con los proyectos en disco.

---

## 3. Módulo `Orders`: árbol y csproj

Tres casos de uso de escritura, cada uno con la forma que le corresponde:
- `PlaceOrder`: alta simple desde back-office (un paso → handler directo).
- `UpsertOrder`: alta o actualización por referencia externa con sincronización de líneas (varios pasos → orchestrator, `07`).
- `CancelOrder`: cambio de estado (un paso → handler directo).

```
src/Modules/Orders/
├── Acme.Modules.Orders.csproj
├── Domain/
│   ├── Order.cs
│   ├── OrderLine.cs
│   └── OrderStatus.cs
├── Application/
│   ├── OrderErrors.cs
│   ├── OrdersApplicationRegistration.cs
│   ├── Commands/
│   │   ├── PlaceOrder/        PlaceOrderCommand.cs (+ PlaceOrderLine) · PlaceOrderValidator.cs · PlaceOrderHandler.cs
│   │   ├── UpsertOrder/       UpsertOrderCommand.cs · UpsertOrderValidator.cs · UpsertOrderHandler.cs   (07)
│   │   └── CancelOrder/       CancelOrderCommand.cs · CancelOrderValidator.cs · CancelOrderHandler.cs
│   ├── Queries/
│   │   ├── GetOrderById/      GetOrderByIdQuery.cs · OrderDto.cs · OrderByIdSpec.cs · GetOrderByIdHandler.cs
│   │   └── ListOrders/        ListOrdersQuery.cs · OrderSummaryDto.cs · ListOrdersValidator.cs · OrdersPageSpec.cs · ListOrdersHandler.cs
│   ├── Specifications/        OrderByIdForUpdateSpec.cs · OrderByExternalReferenceForUpdateSpec.cs
│   └── Orchestrators/         (07-orchestrators.md)
├── Infrastructure/
│   ├── OrdersInfrastructureExtensions.cs
│   └── Persistence/
│       ├── OrdersDbContext.cs
│       ├── OrdersSchema.cs
│       └── Configurations/    OrderConfiguration.cs · OrderLineConfiguration.cs
└── Api/
    ├── OrdersModule.cs        (IModule + IModulePersistence + IProvidesAuthorizationPolicies)
    ├── OrdersEndpoints.cs
    └── Requests/              PlaceOrderRequest.cs · UpsertOrderRequest.cs · ListOrdersRequest.cs
```

Convenciones:
- **Una carpeta por caso de uso**: mensaje + validador + handler + DTOs + specification propia.
- **Namespace = carpeta** (`Acme.Modules.Orders.Application.Commands.PlaceOrder`). Los tests de capas usan los prefijos `.Domain`, `.Application`, `.Infrastructure`, `.Api`.
- Mensajes, DTOs y entidades `public`; handlers, validadores, orchestrators, specifications y endpoints `internal sealed`. El escaneo de `AddRequestHandlers` encuentra tipos internos.
- Códigos de error `"<modulo>.<motivo>"` en snake_case.

```xml
<!-- src/Modules/Orders/Acme.Modules.Orders.csproj -->
<Project Sdk="Microsoft.NET.Sdk">

  <!-- One project per module; layers are folders/namespaces enforced by Acme.ArchitectureTests (R-019). -->
  <PropertyGroup>
    <RootNamespace>Acme.Modules.Orders</RootNamespace>
  </PropertyGroup>

  <ItemGroup>
    <FrameworkReference Include="Microsoft.AspNetCore.App" />
  </ItemGroup>

  <ItemGroup>
    <PackageReference Include="Microsoft.EntityFrameworkCore.SqlServer" />
    <PackageReference Include="Ardalis.Specification" />
  </ItemGroup>

  <ItemGroup>
    <ProjectReference Include="..\..\Shared\Acme.Shared.Contracts\Acme.Shared.Contracts.csproj" />
    <ProjectReference Include="..\..\Shared\Acme.Shared.Application\Acme.Shared.Application.csproj" />
    <ProjectReference Include="..\..\Shared\Acme.Shared.Api\Acme.Shared.Api.csproj" />
    <ProjectReference Include="..\..\Shared\Acme.Shared.Persistence\Acme.Shared.Persistence.csproj" />
    <!-- Infrastructure layer only: AddWritableDbContext, auditing, outbox mapping (03, 04). -->
    <ProjectReference Include="..\..\Shared\Acme.Shared.Persistence.EntityFramework\Acme.Shared.Persistence.EntityFramework.csproj" />
  </ItemGroup>

  <ItemGroup>
    <InternalsVisibleTo Include="Acme.Modules.Orders.Tests" />
  </ItemGroup>

</Project>
```

Sin `Version=`: versiones en `Directory.Packages.props`. Un módulo **nunca** referencia Dapper, SDKs de exportadores de telemetría ni otro `Acme.Modules.*` (AR-13, AR-14, AR-16 en `06`).

---

## 4. Domain

Agregado `Order` con la forma de `07-orchestrators.md` (allí la lógica de líneas) y las interfaces de auditoría y borrado lógico de `03-persistencia-y-unit-of-work.md` §11.

```csharp
namespace Acme.Modules.Orders.Domain;

public enum OrderStatus { Draft, Pending, Confirmed, Cancelled }

public sealed class Order : IAuditable, ISoftDeletable
{
    private readonly List<OrderLine> _lines = [];

    private Order() { } // EF

    public Guid Id { get; private set; }

    /// <summary>Human-facing order number, generated here (no DB round-trip needed).</summary>
    public string Number { get; private set; } = default!;

    /// <summary>Identifier assigned by the client system; unique per customer.</summary>
    public string ExternalReference { get; private set; } = default!;

    public string CustomerId { get; private set; } = default!;
    public string ShippingAddress { get; private set; } = default!;
    public OrderStatus Status { get; private set; }
    public IReadOnlyCollection<OrderLine> Lines => _lines;

    // Stamped by AuditAndSoftDeleteInterceptor (03).
    public DateTime CreatedAtUtc { get; set; }
    public string CreatedBy { get; set; } = string.Empty;
    public DateTime? ModifiedAtUtc { get; set; }
    public string? ModifiedBy { get; set; }
    public bool IsDeleted { get; set; }

    public static Order Create(string externalReference, string customerId, string shippingAddress)
    {
        var id = Guid.CreateVersion7();
        return new Order
        {
            Id = id,
            Number = $"ORD-{id:N}"[..16].ToUpperInvariant(),
            ExternalReference = externalReference,
            CustomerId = customerId,
            ShippingAddress = shippingAddress,
            Status = OrderStatus.Draft,
        };
    }

    public bool CanBeEdited => Status is OrderStatus.Draft or OrderStatus.Pending;

    public bool CanBeCancelled => Status is not OrderStatus.Cancelled;

    /// <summary>Returns true when something actually changed.</summary>
    public bool UpdateDetails(string shippingAddress)
    {
        if (string.Equals(ShippingAddress, shippingAddress, StringComparison.Ordinal)) return false;
        ShippingAddress = shippingAddress;
        return true;
    }

    public OrderLine AddLine(string sku, int quantity, decimal unitPrice)
    {
        var line = OrderLine.Create(Id, sku, quantity, unitPrice);
        _lines.Add(line);
        return line;
    }

    public void RemoveLine(OrderLine line) => _lines.Remove(line);

    public void Confirm()
    {
        if (!CanBeEdited) throw new InvalidOperationException($"Order {Id} cannot be confirmed from {Status}.");
        if (_lines.Count == 0) throw new InvalidOperationException($"Order {Id} has no lines.");
        Status = OrderStatus.Confirmed;
    }

    public void Cancel()
    {
        // Defensive invariant: handlers check CanBeCancelled first and return a business Result.
        if (!CanBeCancelled) throw new InvalidOperationException($"Order {Id} is already cancelled.");
        Status = OrderStatus.Cancelled;
    }
}
```

```csharp
namespace Acme.Modules.Orders.Domain;

public sealed class OrderLine : ISoftDeletable
{
    private OrderLine() { } // EF

    public Guid Id { get; private set; }
    public Guid OrderId { get; private set; }
    public string Sku { get; private set; } = default!;
    public int Quantity { get; private set; }
    public decimal UnitPrice { get; private set; }

    // Set by AuditAndSoftDeleteInterceptor (03 §11): a cascaded delete of the order or an orphan removal
    // (Order.RemoveLine) becomes UPDATE IsDeleted = 1 instead of a physical DELETE.
    public bool IsDeleted { get; set; }

    internal static OrderLine Create(Guid orderId, string sku, int quantity, decimal unitPrice) => new()
    {
        Id = Guid.CreateVersion7(), OrderId = orderId, Sku = sku, Quantity = quantity, UnitPrice = unitPrice,
    };

    /// <summary>Returns true when something actually changed.</summary>
    internal bool Apply(int quantity, decimal unitPrice)
    {
        if (Quantity == quantity && UnitPrice == unitPrice) return false;
        Quantity = quantity;
        UnitPrice = unitPrice;
        return true;
    }
}
```

Reglas del Domain: setters privados (salvo las columnas que estampa el interceptor), constructor privado para EF, fábrica estática, métodos de intención que devuelven si hubo cambio. Sin EF ni ASP.NET (AR-01, AR-05). Las invariantes que "no deberían pasar" lanzan; los fallos de negocio esperables se comprueban en Application y se devuelven como `Result`.

---

## 5. Application: comandos

### 5.1 Errores del módulo

`Error` y `ErrorType` (incluido `Forbidden`) se definen en `01-arquitectura-y-modulos.md`.

```csharp
namespace Acme.Modules.Orders.Application;

internal static class OrderErrors
{
    public static Error NotFound(Guid orderId) => Error.NotFound(
        "orders.not_found", $"Order {orderId} was not found.");

    public static Error NotEditable(Guid orderId, OrderStatus status) => Error.Conflict(
        "orders.not_editable", $"Order {orderId} cannot be edited in status {status}.");

    public static Error NotCancellable(Guid orderId) => Error.Conflict(
        "orders.not_cancellable", $"Order {orderId} is already cancelled.");

    public static Error NotOwner(Guid orderId) => Error.Forbidden(
        "orders.not_owner", $"Order {orderId} belongs to another customer.");

    public static Error DuplicatedSku(string sku) => Error.Validation(
        "orders.duplicated_sku", $"SKU '{sku}' appears more than once.", member: "lines");
}
```

### 5.2 `PlaceOrder` (un paso: handler directo)

```csharp
namespace Acme.Modules.Orders.Application.Commands.PlaceOrder;

public sealed record PlaceOrderLine(string Sku, int Quantity, decimal UnitPrice);

public sealed record PlaceOrderCommand(
    string CustomerId,
    string ShippingAddress,
    IReadOnlyList<PlaceOrderLine> Lines) : ICommand<Result<Guid>>;
```

```csharp
namespace Acme.Modules.Orders.Application.Commands.PlaceOrder;

internal sealed class PlaceOrderValidator : IValidator<PlaceOrderCommand>
{
    public IEnumerable<ValidationFailure> Validate(PlaceOrderCommand command)
    {
        if (string.IsNullOrWhiteSpace(command.CustomerId))
            yield return new("customerId", "Customer is required.", "orders.customer_required");

        if (string.IsNullOrWhiteSpace(command.ShippingAddress))
            yield return new("shippingAddress", "Shipping address is required.", "orders.address_required");

        if (command.Lines.Count == 0)
            yield return new("lines", "An order needs at least one line.", "orders.lines_required");

        if (command.Lines.GroupBy(l => l.Sku, StringComparer.OrdinalIgnoreCase).Any(g => g.Count() > 1))
            yield return new("lines", "Each SKU can appear only once.", "orders.duplicated_sku");

        for (var i = 0; i < command.Lines.Count; i++)
        {
            if (command.Lines[i].Quantity <= 0)
                yield return new($"lines[{i}].quantity", "Quantity must be positive.", "orders.quantity_positive");
            if (command.Lines[i].UnitPrice < 0)
                yield return new($"lines[{i}].unitPrice", "Unit price cannot be negative.", "orders.price_not_negative");
        }
    }
}
```

`IValidator<T>` y `ValidationFailure(string Member, string Message, string? Code)` están en `02-dispatcher-y-pipeline.md` §9. Los miembros van en camelCase, como los envía el cliente.

```csharp
namespace Acme.Modules.Orders.Application.Commands.PlaceOrder;

internal sealed class PlaceOrderHandler(IRepository<Order> orders)
    : ICommandHandler<PlaceOrderCommand, Result<Guid>>
{
    public Task<Result<Guid>> HandleAsync(PlaceOrderCommand command, CancellationToken ct)
    {
        // Orders placed from the back office get a generated external reference.
        var order = Order.Create($"BO-{Guid.CreateVersion7():N}", command.CustomerId, command.ShippingAddress);
        foreach (var line in command.Lines)
        {
            order.AddLine(line.Sku, line.Quantity, line.UnitPrice);
        }

        orders.Add(order); // tracked only: TransactionBehavior commits once on success
        return Task.FromResult<Result<Guid>>(order.Id);
    }
}
```

### 5.3 `UpsertOrder` (varios pasos: orchestrator)

Comando, validador, handler y orchestrator completos en `07-orchestrators.md` §6. Forma:

```csharp
namespace Acme.Modules.Orders.Application.Commands.UpsertOrder;

public sealed record UpsertOrderCommand(
    string ExternalReference,
    string ShippingAddress,
    IReadOnlyList<OrderLineDto> Lines) : ICommand<Result<UpsertOrderResult>>;

public sealed record OrderLineDto(string Sku, int Quantity, decimal UnitPrice);

public sealed record UpsertOrderResult(Guid OrderId, bool Created);

internal sealed class UpsertOrderHandler(
    IUpsertOrderOrchestrator orchestrator,
    ICurrentUser currentUser) : ICommandHandler<UpsertOrderCommand, Result<UpsertOrderResult>>
{
    public Task<Result<UpsertOrderResult>> HandleAsync(UpsertOrderCommand command, CancellationToken ct)
        => orchestrator.UpsertAsync(command, currentUser.UserId, ct);
}
```

`UpsertOrder` es el flujo del cliente final: el `customerId` sale del usuario autenticado (`ICurrentUser`, `02` §13), no del body.

### 5.4 `CancelOrder` (un paso: handler directo)

```csharp
namespace Acme.Modules.Orders.Application.Commands.CancelOrder;

public sealed record CancelOrderCommand(Guid OrderId) : ICommand<Result>;

internal sealed class CancelOrderValidator : IValidator<CancelOrderCommand>
{
    public IEnumerable<ValidationFailure> Validate(CancelOrderCommand command)
    {
        if (command.OrderId == Guid.Empty)
            yield return new("orderId", "OrderId is required.", "orders.id_required");
    }
}

internal sealed class CancelOrderHandler(
    IRepository<Order> orders,
    ICurrentUser currentUser) : ICommandHandler<CancelOrderCommand, Result>
{
    public async Task<Result> HandleAsync(CancelOrderCommand command, CancellationToken ct)
    {
        // IRepository<T> reads WITH tracking (03 §3.1): we are going to modify the entity.
        var order = await orders.FirstOrDefaultAsync(new OrderByIdForUpdateSpec(command.OrderId), ct);

        if (order is null) return OrderErrors.NotFound(command.OrderId);
        if (order.CustomerId != currentUser.UserId) return OrderErrors.NotOwner(order.Id);
        if (!order.CanBeCancelled) return OrderErrors.NotCancellable(order.Id);

        order.Cancel();

        // No SaveChanges here: TransactionBehavior commits because the result is a success.
        return Result.Success();
    }
}
```

```csharp
namespace Acme.Modules.Orders.Application.Specifications;

internal sealed class OrderByIdForUpdateSpec : SingleResultSpecification<Order>
{
    public OrderByIdForUpdateSpec(Guid orderId) =>
        Query.Where(o => o.Id == orderId).AsTracking();
}
```

`AsTracking()` es redundante con `IRepository<T>` (que ya lee con tracking) pero deja la intención explícita y protege si la spec se usa con otro repositorio. `OrderByExternalReferenceForUpdateSpec` está en `07` §6.3.

### 5.5 Registro de Application

```csharp
namespace Acme.Modules.Orders.Application;

internal static class OrdersApplicationRegistration
{
    public static IServiceCollection AddOrdersApplication(this IServiceCollection services)
    {
        // Handlers + validators of this assembly (02 §5). Per module, not a host-wide scan.
        services.AddRequestHandlers(typeof(OrdersApplicationRegistration).Assembly);

        services.AddScoped<IUpsertOrderOrchestrator, UpsertOrderOrchestrator>();
        services.AddScoped<ISyncOrderLinesOrchestrator, SyncOrderLinesOrchestrator>();
        return services;
    }
}
```

---

## 6. Application: queries y specifications

### 6.1 Detalle por id (specification de proyección)

```csharp
namespace Acme.Modules.Orders.Application.Queries.GetOrderById;

public sealed record GetOrderByIdQuery(Guid OrderId) : IQuery<Result<OrderDto>>;

public sealed record OrderDto(Guid Id, string Number, string Status)
{
    public string ExternalReference { get; init; } = string.Empty;
    public string ShippingAddress { get; init; } = string.Empty;
    public IReadOnlyList<OrderLineDetailsDto> Lines { get; init; } = [];
}

public sealed record OrderLineDetailsDto(string Sku, int Quantity, decimal UnitPrice);
```

```csharp
namespace Acme.Modules.Orders.Application.Queries.GetOrderById;

/// <summary>
/// Projection spec: EF translates the Select into SQL and materializes the DTO.
/// IQueryable never leaves Infrastructure (R-004): the handler only sees the DTO.
/// </summary>
internal sealed class OrderByIdSpec : SingleResultSpecification<Order, OrderDto>
{
    public OrderByIdSpec(Guid orderId)
    {
        Query.Where(o => o.Id == orderId);
        Query.Select(o => new OrderDto(o.Id, o.Number, o.Status.ToString())
        {
            ExternalReference = o.ExternalReference,
            ShippingAddress = o.ShippingAddress,
            Lines = o.Lines
                .OrderBy(l => l.Sku)
                .Select(l => new OrderLineDetailsDto(l.Sku, l.Quantity, l.UnitPrice))
                .ToList(),
        });
    }
}
```

```csharp
namespace Acme.Modules.Orders.Application.Queries.GetOrderById;

internal sealed class GetOrderByIdHandler(IReadRepository<Order> orders)
    : IQueryHandler<GetOrderByIdQuery, Result<OrderDto>>
{
    public async Task<Result<OrderDto>> HandleAsync(GetOrderByIdQuery query, CancellationToken ct)
    {
        var dto = await orders.SingleOrDefaultAsync(new OrderByIdSpec(query.OrderId), ct);
        return dto is null ? OrderErrors.NotFound(query.OrderId) : dto;
    }
}
```

Sin validador: el route constraint `{orderId:guid}` ya lo valida. Los **comandos** siempre tienen validador (AR-10 en `06`); las queries solo si tienen reglas.

### 6.2 Listado paginado

```csharp
namespace Acme.Modules.Orders.Application.Queries.ListOrders;

public sealed record ListOrdersQuery(string? CustomerId, OrderStatus? Status, int Page, int PageSize)
    : IQuery<Result<PagedResult<OrderSummaryDto>>>;

public sealed record OrderSummaryDto(
    Guid Id, string Number, string CustomerId, string Status, int LineCount, DateTime CreatedAtUtc);
```

`PagedResult<T>` vive en `Acme.Shared.Contracts` (cruza el límite HTTP de todos los módulos):

```csharp
namespace Acme.Shared.Contracts.Paging;

public sealed record PagedResult<T>(IReadOnlyList<T> Items, int Page, int PageSize, int TotalCount)
{
    public int TotalPages => PageSize == 0 ? 0 : (int)Math.Ceiling(TotalCount / (double)PageSize);
}
```

```csharp
namespace Acme.Modules.Orders.Application.Queries.ListOrders;

internal sealed class ListOrdersValidator : IValidator<ListOrdersQuery>
{
    public const int MaxPageSize = 100;

    public IEnumerable<ValidationFailure> Validate(ListOrdersQuery query)
    {
        if (query.Page < 1)
            yield return new("page", "Page must be 1 or greater.", "orders.page_invalid");
        if (query.PageSize is < 1 or > MaxPageSize)
            yield return new("pageSize", $"PageSize must be between 1 and {MaxPageSize}.", "orders.page_size_invalid");
    }
}

/// <summary>Filter + stable order + page + projection. CountAsync ignores Skip/Take (03 §3.1).</summary>
internal sealed class OrdersPageSpec : Specification<Order, OrderSummaryDto>
{
    public OrdersPageSpec(string? customerId, OrderStatus? status, int page, int pageSize)
    {
        if (customerId is not null) Query.Where(o => o.CustomerId == customerId);
        if (status is not null) Query.Where(o => o.Status == status);

        Query.OrderByDescending(o => o.CreatedAtUtc).ThenBy(o => o.Id) // stable order for paging
             .Skip((page - 1) * pageSize)
             .Take(pageSize);

        Query.Select(o => new OrderSummaryDto(
            o.Id, o.Number, o.CustomerId, o.Status.ToString(), o.Lines.Count, o.CreatedAtUtc));
    }
}

internal sealed class ListOrdersHandler(IReadRepository<Order> orders)
    : IQueryHandler<ListOrdersQuery, Result<PagedResult<OrderSummaryDto>>>
{
    public async Task<Result<PagedResult<OrderSummaryDto>>> HandleAsync(ListOrdersQuery query, CancellationToken ct)
    {
        var spec = new OrdersPageSpec(query.CustomerId, query.Status, query.Page, query.PageSize);
        var total = await orders.CountAsync(spec, ct);
        var items = await orders.ListAsync(spec, ct);
        return new PagedResult<OrderSummaryDto>(items, query.Page, query.PageSize, total);
    }
}
```

Si un listado necesita SQL a medida (CTE, funciones de ventana), el handler usa `ISqlQueryExecutor<OrdersDbContext>` (puerto de `03`) y el módulo declara `SqlExecutorContexts => [typeof(OrdersDbContext)]`. Nunca Dapper directo (R-005).

---

## 7. Infrastructure

### 7.1 Esquema, configuraciones y DbContext

La configuración del dueño se agrupa en `ConfigureOrdersSchema()` para que la apliquen el contexto de ejecución **y** el contexto de diseño de migraciones (`03` §11.4).

```csharp
namespace Acme.Modules.Orders.Infrastructure.Persistence.Configurations;

public sealed class OrderConfiguration : IEntityTypeConfiguration<Order>
{
    public void Configure(EntityTypeBuilder<Order> builder)
    {
        builder.ToTable("Orders", OrdersSchema.Name);
        builder.HasKey(o => o.Id);
        builder.Property(o => o.Id).ValueGeneratedNever(); // Guid v7 generated by the entity

        builder.Property(o => o.Number).HasMaxLength(16).IsRequired();
        builder.Property(o => o.ExternalReference).HasMaxLength(64).IsRequired();
        builder.Property(o => o.CustomerId).HasMaxLength(64).IsRequired();
        builder.Property(o => o.ShippingAddress).HasMaxLength(512).IsRequired();
        builder.Property(o => o.Status).HasConversion<string>().HasMaxLength(16);
        builder.Property(o => o.CreatedBy).HasMaxLength(128).IsRequired();
        builder.Property(o => o.ModifiedBy).HasMaxLength(128);

        builder.HasIndex(o => o.Number).IsUnique().HasFilter("[IsDeleted] = 0");
        builder.HasIndex(o => new { o.CustomerId, o.ExternalReference }).IsUnique().HasFilter("[IsDeleted] = 0");
        builder.HasIndex(o => new { o.CustomerId, o.CreatedAtUtc });

        // Cascade (not Restrict): removing a line from Order.Lines is an orphan removal, which a Restrict
        // relationship rejects. Both Order and OrderLine are ISoftDeletable, so the interceptor turns the cascaded
        // delete and the orphan removal into soft deletes (03 §11).
        builder.HasMany(o => o.Lines).WithOne().HasForeignKey(l => l.OrderId).OnDelete(DeleteBehavior.Cascade);
        builder.Navigation(o => o.Lines).HasField("_lines").UsePropertyAccessMode(PropertyAccessMode.Field);
    }
}

public sealed class OrderLineConfiguration : IEntityTypeConfiguration<OrderLine>
{
    public void Configure(EntityTypeBuilder<OrderLine> builder)
    {
        builder.ToTable("OrderLines", OrdersSchema.Name);
        builder.HasKey(l => l.Id);
        builder.Property(l => l.Id).ValueGeneratedNever();
        builder.Property(l => l.Sku).HasMaxLength(64).IsRequired();
        builder.Property(l => l.UnitPrice).HasPrecision(18, 4);
        // Filtered: a soft-deleted line must not block re-adding the same SKU.
        builder.HasIndex(l => new { l.OrderId, l.Sku }).IsUnique().HasFilter("[IsDeleted] = 0");
    }
}
```

```csharp
namespace Acme.Modules.Orders.Infrastructure.Persistence;

/// <summary>Everything Orders OWNS. Applied by OrdersDbContext and by the design-time migrations context.</summary>
public static class OrdersSchema
{
    public const string Name = "orders";

    public static ModelBuilder ConfigureOrdersSchema(this ModelBuilder modelBuilder) => modelBuilder
        .ApplyConfiguration(new OrderConfiguration())
        .ApplyConfiguration(new OrderLineConfiguration());
}
```

```csharp
namespace Acme.Modules.Orders.Infrastructure.Persistence;

/// <summary>
/// Runtime context of Orders. Writes only the "orders" schema (R-002). Lives in Infrastructure so no handler
/// can depend on it (R-003). Migrations come from the design-time context; never applied at startup (R-010).
/// Constructor takes ONLY options: the architecture tests build the model offline.
/// </summary>
public sealed class OrdersDbContext(DbContextOptions<OrdersDbContext> options) : DbContext(options)
{
    // Public DbSet = aggregate root this context writes => AddEfPersistence registers IRepository<Order> (03 §7).
    // OrderLine has no DbSet: it is written through the Order aggregate.
    public DbSet<Order> Orders => Set<Order>();

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        base.OnModelCreating(modelBuilder);
        modelBuilder.ConfigureOrdersSchema();

        // Orders has no external side effects. A module that produces outbox messages adds here
        // modelBuilder.ApplyOutboxProducer() (maps OutboxMessage + ProcessedOperation as InsertOnly, 04 §3.3)
        // and declares IModulePersistence.OutboxProducerContext.

        modelBuilder.ApplySoftDeleteQueryFilters(); // last (03 §11)
    }
}
```

### 7.2 Registro de Infrastructure

```csharp
namespace Acme.Modules.Orders.Infrastructure;

public static class OrdersInfrastructureExtensions
{
    public static IServiceCollection AddOrdersInfrastructure(this IServiceCollection services)
    {
        // DbContext + audit/soft-delete + table-access guard interceptors, NoTracking by default (03 §10).
        services.AddWritableDbContext<OrdersDbContext>();

        // Repositories, unit of work, Dapper executors and the outbox producer are NOT registered here: the API host
        // derives them from OrdersModule's IModulePersistence declaration (AddModulePersistence, §2.4).
        // Never an open-generic repository.
        return services;
    }
}
```

`AddEfPersistence<TContext>` registra un `IRepository<T>`/`IReadRepository<T>` **cerrado** por cada `DbSet` público y lanza si dos contextos exponen la misma entidad (`03` §7). Esa es la defensa contra el registro genérico abierto que el último módulo sobrescribe en silencio.

---

## 8. Api

### 8.1 Modelos de petición

Solo carga útil. Correlación, idioma, dispositivo y `operationId` van por cabeceras, request context e idempotencia (`02`, `04`).

```csharp
namespace Acme.Modules.Orders.Api.Requests;

public sealed record PlaceOrderRequest(
    string CustomerId,
    string ShippingAddress,
    IReadOnlyList<PlaceOrderLineRequest>? Lines);

public sealed record PlaceOrderLineRequest(string Sku, int Quantity, decimal UnitPrice);

public sealed record UpsertOrderRequest(string ShippingAddress, IReadOnlyList<UpsertOrderLineRequest>? Lines);

public sealed record UpsertOrderLineRequest(string Sku, int Quantity, decimal UnitPrice);

/// <summary>Bound from the query string with [AsParameters].</summary>
public sealed record ListOrdersRequest(string? CustomerId = null, OrderStatus? Status = null, int Page = 1, int PageSize = 20);
```

### 8.2 La clase del módulo

```csharp
namespace Acme.Modules.Orders.Api;

public sealed class OrdersModule : IModule, IModulePersistence, IProvidesAuthorizationPolicies
{
    public const string ModuleName = "Orders";

    // ASP.NET Core policy names (registered by the host) and the permission codes they require.
    public const string OrdersReadPolicy = "ORDERS_READ";
    public const string OrdersWritePolicy = "ORDERS_WRITE";

    public string Name => ModuleName;

    public IReadOnlyList<Type> WritableDbContexts => [typeof(OrdersDbContext)];

    public IServiceCollection RegisterServices(IServiceCollection services) => services
        .AddOrdersApplication()
        .AddOrdersInfrastructure();

    public IEnumerable<AuthorizationPolicyDescriptor> GetPolicies() =>
    [
        new(OrdersReadPolicy, ["orders.read", "orders.write"]),
        new(OrdersWritePolicy, ["orders.write"]),
    ];

    public void MapEndpoints(IEndpointRouteBuilder endpoints) => endpoints.MapOrdersEndpoints(this);
}
```

El módulo declara políticas como **datos** (`AuthorizationPolicyDescriptor`, en `Acme.Shared.Contracts.Authorization`); el host las convierte en políticas reales en una sola llamada (§12). El módulo no toca tipos de `Microsoft.AspNetCore.Authorization`.

### 8.3 Endpoints

```csharp
namespace Acme.Modules.Orders.Api;

internal static class OrdersEndpoints
{
    public static void MapOrdersEndpoints(this IEndpointRouteBuilder endpoints, IModule module)
    {
        ApiVersionSet versionSet = endpoints
            .NewApiVersionSet(module.Name)
            .HasApiVersion(new ApiVersion(1, 0))
            .Build();

        var group = endpoints
            .MapGroup("/api/v{version:apiVersion}/orders")
            .WithApiVersionSet(versionSet)
            .MapToApiVersion(new ApiVersion(1, 0))
            .WithTags(module.Name)
            .WithModuleOpenApi(module);

        group.MapGet("/{orderId:guid}", async (Guid orderId, ISender sender, CancellationToken ct) =>
                (await sender.SendAsync(new GetOrderByIdQuery(orderId), ct)).ToHttpResult())
            .WithName("GetOrderById")
            .ProducesResult<OrderDto>()
            .RequireAuthorization(OrdersModule.OrdersReadPolicy);

        group.MapGet("/", async ([AsParameters] ListOrdersRequest request, ISender sender, CancellationToken ct) =>
                (await sender.SendAsync(
                    new ListOrdersQuery(request.CustomerId, request.Status, request.Page, request.PageSize), ct)).ToHttpResult())
            .WithName("ListOrders")
            .ProducesResult<PagedResult<OrderSummaryDto>>()
            .RequireAuthorization(OrdersModule.OrdersReadPolicy);

        group.MapPost("/", async (PlaceOrderRequest request, ISender sender, CancellationToken ct) =>
            {
                // Projection only: HTTP request → application command (R-006, R-007).
                var command = new PlaceOrderCommand(
                    request.CustomerId,
                    request.ShippingAddress,
                    request.Lines?.Select(l => new PlaceOrderLine(l.Sku, l.Quantity, l.UnitPrice)).ToList() ?? []);

                return (await sender.SendAsync(command, ct)).ToHttpResult();
            })
            .WithName("PlaceOrder")
            .ProducesResult<Guid>()
            .RequireAuthorization(OrdersModule.OrdersWritePolicy);

        group.MapPut("/by-reference/{externalReference}", async (
                string externalReference,
                UpsertOrderRequest request,
                ISender sender,
                CancellationToken ct) =>
            {
                var command = new UpsertOrderCommand(
                    externalReference,
                    request.ShippingAddress,
                    request.Lines?.Select(l => new OrderLineDto(l.Sku, l.Quantity, l.UnitPrice)).ToList() ?? []);

                return (await sender.SendAsync(command, ct)).ToHttpResult();
            })
            .WithName("UpsertOrder")
            .ProducesResult<UpsertOrderResult>()
            .RequireAuthorization(OrdersModule.OrdersWritePolicy);

        group.MapPost("/{orderId:guid}/cancel", async (Guid orderId, ISender sender, CancellationToken ct) =>
                (await sender.SendAsync(new CancelOrderCommand(orderId), ct)).ToHttpResult())
            .WithName("CancelOrder")
            .ProducesResult()
            .RequireAuthorization(OrdersModule.OrdersWritePolicy);
    }
}
```

Receta de cada endpoint (siempre igual):
1. Parámetros de ruta/query/body + `ISender` + `CancellationToken`.
2. Con body: proyectar el request al comando (solo mapeo).
3. `await sender.SendAsync(...)` y `.ToHttpResult()` (`Result` → 200/204/ProblemDetails, `01`).
4. `.WithName("<Verbo><Recurso>")` único (operationId para generar clientes), `.ProducesResult<T>()`/`.ProducesResult()` (documenta lo mismo que mapea en runtime), `.RequireAuthorization(<política>)`.

Rutas: `/api/v{version}/<recurso-plural-kebab>[/{id:guid}][/<acción>]`; los clientes llaman a `/api/v1/orders`. Para 201 Created usa un helper de `Shared.Api` (`ToCreatedResult`), nunca en el endpoint (`01` §10.3). Las extensiones `AddAcmeApiVersioning`, `WithModuleOpenApi`, `AddAcmeOpenApi`/`UseAcmeOpenApi` (un documento por módulo + `operational`, hub Scalar) están en `01` §10.

---

## 9. Recorrido de una petición

```
HTTP POST /api/v1/orders
  → ExceptionHandler → Correlation → RequestContext → Authentication → Authorization (ORDERS_WRITE)
  → endpoint lambda: PlaceOrderRequest → PlaceOrderCommand
  → ISender.SendAsync
      → ObservabilityPipelineBehavior   (span + log + métrica; el más externo)
      → ValidationPipelineBehavior      (todos los IValidator<T>; fallo → 400 con "errors")
      → AuthorizationPipelineBehavior   (reglas por comando, opcional)
      → IdempotencyBehavior             (solo IReplayableCommand; dedup antes de mutar)        [Nivel 3]
      → TransactionBehavior             (solo comandos; IUnitOfWorkCoordinator.CommitAsync si Result OK)
      → OutboxEnqueuePipelineBehavior   (el más interno; intenciones de outbox en la misma transacción) [Nivel 3]
      → PlaceOrderHandler → IRepository<Order>.Add
  ← Result<Guid> → ToHttpResult() → 200 / 400 / 403 / 404 / 409 / 500 (ProblemDetails)
```

Responsabilidad de cada behavior: `02` §7. AR-07 en `06` comprueba que el host real registra exactamente este orden.

---

## 10. FileStorage

Módulo de servicio compartido **sin endpoints**. El puerto vive en `Acme.Shared.Contracts.Ports.FileStorage` (definido en `01` §5.2), no dentro del módulo: así `Orders` o `DocumentArchive` consumen `IFileStore` sin referenciar `Acme.Modules.FileStorage` (AR-16). El adaptador concreto se cambia (disco local → blob en la nube) sin tocar a los consumidores.

```
src/Shared/Acme.Shared.Contracts/Ports/FileStorage/IFileStore.cs        (+ FileStorageKey)   ← 01 §5.2
src/Modules/FileStorage/
├── Acme.Modules.FileStorage.csproj
├── Api/FileStorageModule.cs
├── Domain/FileStorageDomainMarker.cs
└── Infrastructure/
    ├── FileStorageOptions.cs
    ├── FileStorageInfrastructureExtensions.cs
    ├── LocalFileSystemFileStore.cs
    └── FileStorageLog.cs
```

El puerto se marca `[ProvidedPort]` (atributo vacío en `Acme.Shared.Contracts.Ports`): AR-20 en `06` exige exactamente un proveedor entre los módulos.

```csharp
namespace Acme.Shared.Contracts.Ports;

/// <summary>Marks a capability port that must have exactly one implementation across modules (AR-20).</summary>
[AttributeUsage(AttributeTargets.Interface, Inherited = false)]
public sealed class ProvidedPortAttribute : Attribute;
```

### 10.1 Adaptador local

```csharp
namespace Acme.Modules.FileStorage.Infrastructure;

public sealed class FileStorageOptions
{
    public const string SectionName = "FileStorage";

    [Required, MinLength(1)]
    public string StorageRoot { get; set; } = string.Empty;
}

internal static partial class FileStorageLog
{
    // Source-generated logging. Scalars only: never byte[]/Stream/Base64 (AR-21).
    [LoggerMessage(EventId = 1, Level = LogLevel.Information, Message = "File written. Path={RelativePath} Bytes={Length}")]
    public static partial void FileWritten(ILogger logger, string relativePath, int length);

    [LoggerMessage(EventId = 2, Level = LogLevel.Information, Message = "File deleted. Path={RelativePath}")]
    public static partial void FileDeleted(ILogger logger, string relativePath);
}
```

```csharp
namespace Acme.Modules.FileStorage.Infrastructure;

/// <summary>
/// IFileStore on the local file system (first phase; a cloud adapter replaces it behind the same port).
/// - Key segments are validated and the resolved path must stay under the root (no "..", no rooted paths).
/// - Writes go to a temp file and are moved into place: readers never see half-written files.
/// - Same key overwrites (idempotent, last write wins). A missing file is a failure Result, not an exception.
/// </summary>
internal sealed class LocalFileSystemFileStore : IFileStore
{
    private static readonly SearchValues<char> AllowedSegmentChars =
        SearchValues.Create("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.");

    private readonly string _root;
    private readonly ILogger<LocalFileSystemFileStore> _logger;

    public LocalFileSystemFileStore(IOptions<FileStorageOptions> options, ILogger<LocalFileSystemFileStore> logger)
    {
        _root = Path.GetFullPath(options.Value.StorageRoot);
        _logger = logger;
    }

    public async Task<Result> WriteAsync(FileStorageKey key, byte[] content, CancellationToken ct = default)
    {
        if (!TryResolve(key, out var fullPath, out var error)) return error;

        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        var tempPath = $"{fullPath}.{Guid.NewGuid():N}.tmp";
        try
        {
            await File.WriteAllBytesAsync(tempPath, content, ct);
            File.Move(tempPath, fullPath, overwrite: true);
        }
        finally
        {
            if (File.Exists(tempPath)) File.Delete(tempPath);
        }

        FileStorageLog.FileWritten(_logger, key.FullRelativePath, content.Length);
        return Result.Success();
    }

    public async Task<Result<byte[]>> ReadAsync(FileStorageKey key, CancellationToken ct = default)
    {
        if (!TryResolve(key, out var fullPath, out var error)) return error;
        if (!File.Exists(fullPath))
            return Error.NotFound("file_storage.not_found", $"File not found: {key.FullRelativePath}");

        return await File.ReadAllBytesAsync(fullPath, ct);
    }

    public Task<Result<bool>> ExistsAsync(FileStorageKey key, CancellationToken ct = default) =>
        Task.FromResult(TryResolve(key, out var fullPath, out var error)
            ? Result.Success(File.Exists(fullPath))
            : Result.Failure<bool>(error));

    public Task<Result> DeleteAsync(FileStorageKey key, CancellationToken ct = default)
    {
        if (!TryResolve(key, out var fullPath, out var error)) return Task.FromResult<Result>(error);

        if (File.Exists(fullPath))
        {
            File.Delete(fullPath);
            FileStorageLog.FileDeleted(_logger, key.FullRelativePath);
        }

        return Task.FromResult(Result.Success());
    }

    private bool TryResolve(FileStorageKey key, out string fullPath, out Error error)
    {
        fullPath = string.Empty;
        error = Error.None;

        var segments = new[] { key.Area, key.FileName }.Concat(key.RelativePath.Split('/'));
        if (segments.Any(s => s.Length == 0 || s is "." or ".." || s.AsSpan().ContainsAnyExcept(AllowedSegmentChars)))
        {
            error = Error.Validation("file_storage.invalid_key", "The file key contains an invalid segment.", member: "key");
            return false;
        }

        fullPath = Path.GetFullPath(Path.Combine(_root, key.FullRelativePath.Replace('/', Path.DirectorySeparatorChar)));
        if (!fullPath.StartsWith(_root + Path.DirectorySeparatorChar, StringComparison.Ordinal))
        {
            error = Error.Validation("file_storage.invalid_key", "The file key escapes the storage root.", member: "key");
            return false;
        }

        return true;
    }
}
```

### 10.2 Registro y módulo

```csharp
namespace Acme.Modules.FileStorage.Infrastructure;

public static class FileStorageInfrastructureExtensions
{
    public static IServiceCollection AddFileStorageInfrastructure(this IServiceCollection services)
    {
        services.AddOptions<FileStorageOptions>()
            .BindConfiguration(FileStorageOptions.SectionName)
            .ValidateDataAnnotations()
            .ValidateOnStart(); // the attributes are enforced, not decorative

        services.AddSingleton<IFileStore, LocalFileSystemFileStore>();
        return services;
    }
}
```

```csharp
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

Fábrica de claves en el módulo consumidor (claves estables, sin fecha, para que un reintento caiga en la misma clave):

```csharp
namespace Acme.Modules.Orders.Application;

internal static class OrderFileKeys
{
    public static FileStorageKey DeliveryNote(string customerId, string orderNumber) =>
        new("orders", customerId, $"{orderNumber}-delivery-note.pdf");
}
```

Si escribir el fichero es un efecto que debe ocurrir **después** del commit, el handler no llama a `IFileStore`: declara una intención de outbox (`04`).

---

## 11. Authorization

Módulo de servicio compartido que **lee** tablas de identidad y permisos que escribe otro sistema. Ofrece puertos y **no** es un `IModule` (no tiene rutas): `01` lo cablea con `AddAuthorizationModule()` desde el host.

- Puertos en `Acme.Shared.Contracts.Authorization`: `IIdentityResolver` (claims del proveedor OIDC → id interno), `IUserPermissionsQuery`, `ICurrentUserContextQuery`, `IProvidesAuthorizationPolicies`, `AuthorizationPolicyDescriptor`, `AcmePolicies`.
- Implementaciones en `Acme.Modules.Authorization/Infrastructure`. Solo `Acme.Api` referencia el proyecto, para llamar a `AddAuthorizationModule()` (AR-17).
- Su contexto deriva de `ReadOnlyDbContext` (`03` §9): sin tracking, `SaveChanges*` lanzan, comandos de escritura rechazados, tablas anotadas `ReadOnly` y fuera de migraciones.

### 11.1 Puerto

```csharp
namespace Acme.Shared.Contracts.Authorization;

[ProvidedPort]
public interface IUserPermissionsQuery
{
    /// <summary>True when the enabled user holds at least one of the codes through any non-deleted role assignment.</summary>
    Task<bool> HasAnyPermissionAsync(string userId, IReadOnlySet<string> permissionCodes, CancellationToken ct);
}
```

### 11.2 Contexto de solo lectura

```csharp
namespace Acme.Modules.Authorization.Infrastructure.Persistence;

public sealed class AuthorizationReadDbContext(DbContextOptions<AuthorizationReadDbContext> options)
    : ReadOnlyDbContext(options)
{
    public DbSet<UserRecord> Users => Set<UserRecord>();
    public DbSet<UserRoleRecord> UserRoles => Set<UserRoleRecord>();
    public DbSet<RolePermissionRecord> RolePermissions => Set<RolePermissionRecord>();
    public DbSet<PermissionRecord> Permissions => Set<PermissionRecord>();

    protected override void ConfigureModel(ModelBuilder modelBuilder)
    {
        // Tables owned by the identity administration system: never part of our migrations.
        modelBuilder.Entity<UserRecord>(e =>
        {
            e.ToTable("Users", "identity", t => t.ExcludeFromMigrations());
            e.HasKey(u => u.Id);
        });
        modelBuilder.Entity<UserRoleRecord>(e =>
        {
            e.ToTable("UserRoles", "identity", t => t.ExcludeFromMigrations());
            e.HasKey(x => new { x.UserId, x.RoleId });
        });
        modelBuilder.Entity<RolePermissionRecord>(e =>
        {
            e.ToTable("RolePermissions", "identity", t => t.ExcludeFromMigrations());
            e.HasKey(x => new { x.RoleId, x.PermissionId });
        });
        modelBuilder.Entity<PermissionRecord>(e =>
        {
            e.ToTable("Permissions", "identity", t => t.ExcludeFromMigrations());
            e.HasKey(p => p.Id);
        });
    }
}

public sealed class UserRecord { public string Id { get; set; } = default!; public string Email { get; set; } = default!; public bool IsEnabled { get; set; } }
public sealed class UserRoleRecord { public string UserId { get; set; } = default!; public int RoleId { get; set; } public bool IsDeleted { get; set; } }
public sealed class RolePermissionRecord { public int RoleId { get; set; } public int PermissionId { get; set; } public bool IsDeleted { get; set; } }
public sealed class PermissionRecord { public int Id { get; set; } public string Code { get; set; } = default!; }
```

> Los `*Record` tienen `IsDeleted` pero **no** implementan `ISoftDeletable`: son lecturas de tablas ajenas y el filtro va explícito en la consulta. Las reglas de auditoría/borrado lógico de `06` solo recorren contextos escribibles.

### 11.3 Adaptador

```csharp
namespace Acme.Modules.Authorization.Infrastructure;

internal sealed class UserPermissionsQuery(AuthorizationReadDbContext db) : IUserPermissionsQuery
{
    public async Task<bool> HasAnyPermissionAsync(string userId, IReadOnlySet<string> permissionCodes, CancellationToken ct)
    {
        ArgumentNullException.ThrowIfNull(permissionCodes);
        if (permissionCodes.Count == 0) return false;

        // Codes are compared as stored. Normalize them when written, or use a case-insensitive column collation.
        // Never wrap the column in ToUpper(): it disables the index.
        var codes = permissionCodes.ToArray();

        return await (
            from user in db.Users
            where user.Id == userId && user.IsEnabled
            join userRole in db.UserRoles on user.Id equals userRole.UserId
            join rolePermission in db.RolePermissions on userRole.RoleId equals rolePermission.RoleId
            join permission in db.Permissions on rolePermission.PermissionId equals permission.Id
            where !userRole.IsDeleted && !rolePermission.IsDeleted && codes.Contains(permission.Code)
            select permission.Id).AnyAsync(ct);
    }
}
```

### 11.4 Registro

```csharp
namespace Acme.Modules.Authorization.Infrastructure;

/// <summary>Wired directly by the composition root (no IModule: no routes). Only Acme.Api references this project.</summary>
public static class AuthorizationInfrastructureExtensions
{
    public static IServiceCollection AddAuthorizationModule(this IServiceCollection services)
    {
        services.AddReadOnlyDbContext<AuthorizationReadDbContext>();   // 03 §10

        services.AddScoped<IIdentityResolver, IdentityResolver>();
        services.AddScoped<IUserPermissionsQuery, UserPermissionsQuery>();
        services.AddScoped<ICurrentUserContextQuery, CurrentUserContextQuery>();
        return services;
    }
}
```

### 11.5 Dónde va el puerto

| Caso | Dónde va el puerto | Quién referencia el módulo proveedor |
|---|---|---|
| Lo consume otro módulo o la infraestructura compartida | `Acme.Shared.Contracts.Ports.<Capacidad>` / `.Authorization` | Solo el host (`Acme.Api`, y `Acme.WorkerHost` si aloja sus handlers) |
| De momento solo lo usa el propio módulo | `Application/Capabilities/` del módulo | Nadie; se mueve a `Shared.Contracts` al aparecer un segundo consumidor (`01` §5.2) |

---

## 12. Acme.Api

### 12.1 `ApiServiceRegistration`: todo el registro en un método que los tests pueden llamar

Es el `AddAcmeApi` de `01` §13.2 y `02` §7.2, completado con el cableado de persistencia y outbox de `03`/`04`. El test de orden del pipeline (`02` §17.4, AR-07 en `06`) llama a este mismo método, así que comprueba el registro real.

```csharp
using Acme.Modules.Authorization.Infrastructure;
using Acme.Shared.Api;
using Acme.Shared.Api.Auth;
using Acme.Shared.Api.Health;
using Acme.Shared.Application.Behaviors;
using Acme.Shared.Application.Dispatch;
using Acme.Shared.Contracts.Authorization;
using Acme.Shared.Idempotency;
using Acme.Shared.Outbox;
using Acme.Shared.Persistence.EntityFramework;

namespace Acme.Api;

public static class ApiServiceRegistration
{
    public static IServiceCollection AddAcmeApi(
        this IServiceCollection services, IConfiguration configuration, IHostEnvironment environment)
    {
        // 1. Shared HTTP concerns (all in Acme.Shared.Api, R-007).
        services.AddAcmeApiVersioning();
        services.AddAcmeRequestContext();                        // IRequestContext (02 §11)
        services.AddAcmeCurrentUser();                           // ICurrentUser (02 §11)
        services.AddAcmeAuthentication(configuration, environment);

        // 2. Identity/permission ports (read-only module, not an IModule) + policies: general + every module's
        //    contribution, ONE call, authenticated fallback policy.
        services.AddAuthorizationModule();
        services.AddAcmeAuthorizationPolicies(
            AcmeModules.All.OfType<IProvidesAuthorizationPolicies>().SelectMany(m => m.GetPolicies())
                .Concat(AcmePolicies.GeneralPolicies).ToArray());

        services.AddAcmeExceptionHandling();                     // ProblemDetails, 400/403/500 handlers (01 §11)

        // 3. Mediator. Each module registers its own handlers/validators with AddRequestHandlers (02 §5).
        services.AddAcmeDispatch();

        // 4. Operational surface.
        services.AddAcmeHealthChecks(configuration);             // DB readiness; liveness comes from ServiceDefaults
        services.AddAcmeOpenApi(AcmeModules.All, configuration);

        // 5. Modules (shared services first, then flows).
        foreach (var module in AcmeModules.All)
        {
            module.RegisterServices(services);
        }

        // 6. Host-owned concretes derived from the modules' declarations (§2.4): repositories + UoW (03 §7),
        //    Dapper executors (03 §12, never inside a module, R-005) and keyed outbox producers (04 §5.2).
        services.AddModulePersistence(AcmeModules.All);
        services.AddScoped<IAuditUserProvider, CurrentUserAuditProvider>();     // 03 §11
        services.AddHostedService<PersistenceStartupValidator>();               // 03 §8: one writer per table at startup

        // 7. Level 3 (04): outbox ops surface (read + insert re-drive requests), idempotency store, replay collaborators.
        //    Remove this block in Levels 1-2.
        services.AddWritableDbContext<OutboxOpsDbContext>();     // 03 §10; NOT AddEfPersistence: outside the pipeline commit
        services.AddScoped<OutboxOperationsService>();
        services.AddIdempotency();                               // own IdempotencyDbContext via AddWritableDbContext (04 §8.3)
        services.AddSingleton(configuration.GetSection(IdempotencyOptions.Section).Get<IdempotencyOptions>() ?? new());
        services.AddScoped<IReplayRecoveryDecider, EvidenceReplayRecoveryDecider>();
        services.AddScoped<IReplayAuthorizationGuard, SubmitterReplayAuthorizationGuard>();

        // 8. Pipeline: EXACTLY once, order fixed by stage (02 §7). Level 1: drop UseIdempotency/UseOutboxEnqueue.
        services.AddAcmePipeline(pipeline => pipeline
            .UseObservability()
            .UseValidation()
            .UseAuthorization()
            .UseIdempotency()
            .UseTransaction()
            .UseOutboxEnqueue());

        return services;
    }
}
```

> `DbContextRegistrationExtensions.DefaultConnectionStringName` (`03` §10) debe coincidir con la clave que valida `StartupConfigurationValidator` (`01` §13.3) y con el nombre del recurso de base de datos de la AppHost (§14). Elige un nombre y úsalo en los tres sitios.

### 12.2 `Program.cs`

```csharp
using Acme.Api;
using Acme.Api.Configuration;
using Acme.Shared.Api;
using Acme.Shared.Api.Health;
using Acme.Shared.Api.Observability;
using Acme.Shared.Outbox;

var builder = WebApplication.CreateBuilder(args);

// 1. Fail fast on configuration needed BEFORE the container exists (01 §13.3). Options consumed later are
//    validated where they are registered with ValidateOnStart().
StartupConfigurationValidator.Validate(builder.Configuration, builder.Environment);

// 2. Base OTel pipeline + liveness check + HttpClient resilience, then Acme sources and per-environment exporters.
builder.AddServiceDefaults();
builder.AddAcmeObservability();

// 3. Everything else, in one testable method.
builder.Services.AddAcmeApi(builder.Configuration, builder.Environment);

var app = builder.Build();

// --- Middleware: order matters ---
app.UseAcmeExceptionHandling();   // outermost: exception handler + status code pages
app.UseAcmeCorrelation();         // reads/creates X-Correlation-Id and echoes it
app.UseAcmeRequestContext();      // fills IRequestContext, reusing the correlation id
app.UseAcmeAuthentication();      // UseAuthentication → UseAuthorization → current-user middleware

app.MapAcmeHealthChecks();        // /health/live, /health/ready, /health — anonymous, "operational" document
app.UseAcmeOpenApi(AcmeModules.All, app.Configuration);

foreach (var module in AcmeModules.All)   // same list as registration
{
    module.MapEndpoints(app);
}

app.MapOutboxOpsEndpoints();      // Level 3 ops surface (04 §7), not a business module

// R-010: no migrations at startup. The deployment pipeline applies them (03 §14).
app.Run();

/// <summary>Entry point type for WebApplicationFactory&lt;Program&gt;.</summary>
public partial class Program;
```

### 12.3 Por qué este orden

| Paso | Motivo |
|---|---|
| Validador primero | Un host mal configurado no debe arrancar a medias. |
| ServiceDefaults → AddAcmeObservability | El pipeline OTel base debe existir antes de añadir las fuentes y exportadores propios. |
| Todo en `AddAcmeApi` | Un único sitio que el test de arquitectura invoca y lee (orden real del pipeline, políticas, duplicados). |
| Políticas en una llamada | Un endpoint que pide una política no registrada falla en runtime; una sola llamada evita que una pise a otra. |
| Módulos antes de `AddModulePersistence` | `AddEfPersistence` y `AddOutboxProducer` necesitan el contexto ya registrado por el módulo. |
| `AddAcmePipeline` una vez | Lanza si se llama dos veces: nadie añade behaviors por su cuenta. |
| Middleware | Excepciones fuera de todo; correlación antes del request context; autenticación antes de autorización; endpoints al final. |
| `public partial class Program` | Hace visible el tipo a `WebApplicationFactory<Program>`. |

---

## 13. Acme.WorkerHost

Proceso aparte que **procesa** el outbox (la API solo encola). Misma base de datos y paquetes (R-001). Nivel 3. Los tipos (`OutboxWorker`, `OutboxProcessor`, `EfOutboxStore`, `OutboxHealthCheck`…) se definen en `04` §6.

```csharp
using Acme.Shared.Api.Observability;
using Acme.Shared.Outbox;
using Acme.Shared.Persistence.EntityFramework;
using Acme.WorkerHost;
using Acme.WorkerHost.Configuration;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;

// WebApplication (not Host.CreateApplicationBuilder) only to expose HTTP health endpoints.
var builder = WebApplication.CreateBuilder(args);

// 1. Fail fast: no connection string → nothing to claim.
WorkerStartupConfigurationValidator.Validate(builder.Configuration);

// 2. Same telemetry base as the API + the processor's ActivitySource, so per-message spans continue the trace
//    of the API request that enqueued them.
builder.AddServiceDefaults();
builder.AddAcmeObservability();
builder.Services.AddOpenTelemetry().WithTracing(t => t.AddSource(OutboxProcessor.Source.Name));

// 3. Options and clock.
var workerOptions = builder.Configuration.GetSection(OutboxWorkerOptions.Section).Get<OutboxWorkerOptions>() ?? new();
builder.Services.AddSingleton(workerOptions);
builder.Services.AddSingleton(new OutboxClaimOptions { LeaseSeconds = workerOptions.LeaseSeconds });
builder.Services.AddSingleton(new OutboxRetryOptions());
builder.Services.AddSingleton(TimeProvider.System);

// 4. Request context / current user for message processing (02 §11): handlers that act on behalf of a user.
builder.Services.AddAcmeRequestContext();
builder.Services.AddAcmeCurrentUser();

// 5. Consumer side of the outbox: the ONLY ReadWrite owner of the outbox tables (04 §3.1).
builder.Services.AddWritableDbContext<OutboxDbContext>();      // 03 §10: retries + guard interceptor
builder.Services.AddScoped<IOutboxStore, EfOutboxStore>();
builder.Services.AddSingleton<OutboxProcessor>();
builder.Services.AddSingleton<OutboxRedriveProcessor>();
builder.Services.AddIdempotency();                             // retention purge only: never reserves or finalizes

// 6. Modules contribute handlers (services.AddOutboxHandler<TMessage, THandler>()) and their infrastructure.
//    Adding an external effect is a handler registration in its module, never a new deployment.
foreach (var module in AcmeWorkerModules.All)
{
    module.RegisterWorkerServices(builder.Services);
}

// 7. Hosted services, each fault-isolated: a purge failure never stops delivery.
builder.Services.AddSingleton<OutboxWorkerHealthState>();
builder.Services.AddHostedService<OutboxWorker>();
builder.Services.AddHostedService<RetentionPurgeWorker>();

// 8. Readiness = queue depth + last cycle + parked threshold (04 §6.8).
builder.Services.AddHealthChecks().AddCheck<OutboxHealthCheck>("outbox", tags: ["ready"]);

var app = builder.Build();

// Thin host: health endpoints only, no module routes.
app.MapHealthChecks("/health/live", new HealthCheckOptions { Predicate = c => c.Tags.Contains("live") });
app.MapHealthChecks("/health/ready", new HealthCheckOptions { Predicate = c => c.Tags.Contains("ready") });

// R-010: no migrations at startup. The worker registers no outbox producer: only the API enqueues.
app.Run();
```

`DocumentArchiveModule` implementa los dos lados:

```csharp
namespace Acme.Modules.DocumentArchive.Api;

public sealed class DocumentArchiveModule : IModule, IModulePersistence, IWorkerModule
{
    public const string ModuleName = "DocumentArchive";

    public string Name => ModuleName;

    public IReadOnlyList<Type> WritableDbContexts => [typeof(DocumentArchiveDbContext)];

    // Its context calls modelBuilder.ApplyOutboxProducer(); the API host wires
    // AddOutboxProducer<DocumentArchiveDbContext>(this assembly, "DocumentArchive") from this declaration.
    public Type? OutboxProducerContext => typeof(DocumentArchiveDbContext);

    // API side: handlers, validators, DbContext.
    public IServiceCollection RegisterServices(IServiceCollection services) => services
        .AddDocumentArchiveApplication()
        .AddDocumentArchiveInfrastructure();

    // Worker side: its context + repositories, IExternalDmsClient (typed HttpClient without automatic retries:
    // the outbox retries), AddOutboxHandler<UploadDocument, UploadDocumentHandler>() and the retention worker.
    public IServiceCollection RegisterWorkerServices(IServiceCollection services) =>
        services.AddDocumentArchiveWorker();   // 04 §10.5

    public void MapEndpoints(IEndpointRouteBuilder endpoints) => endpoints.MapDocumentArchiveEndpoints();
}
```

El ejemplo completo de `DocumentArchive` (comando reintentable, intención de outbox, handler del worker, aparcado y re-drive) está en `04` §10.

---

## 14. AppHost y ServiceDefaults

### 14.1 `Acme.AppHost` (Aspire, solo desarrollo local)

```csharp
var builder = DistributedApplication.CreateBuilder(args);

// Local SQL Server container. Resource name "Default" => the services receive ConnectionStrings__Default,
// exactly the name the modules read. To use an existing shared database instead, replace both lines with
//   var db = builder.AddConnectionString("Default");   (value in user-secrets, never committed)
var sql = builder.AddSqlServer("sql").WithDataVolume();
var db = sql.AddDatabase("Default", databaseName: "acme");

builder.AddProject<Projects.Acme_Api>("acme-api")
    .WithReference(db)
    .WaitFor(db);

// The worker delivers what the API enqueues: start it together with the API.
builder.AddProject<Projects.Acme_WorkerHost>("acme-worker")
    .WithReference(db)
    .WaitFor(db);

builder.Build().Run();
```

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <!-- Use the Aspire SDK version your team has standardized on. -->
  <Sdk Name="Aspire.AppHost.Sdk" Version="13.0.0" />
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net10.0</TargetFramework>
    <IsAspireHost>true</IsAspireHost>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Aspire.Hosting.SqlServer" />
  </ItemGroup>
  <ItemGroup>
    <ProjectReference Include="..\Acme.Api\Acme.Api.csproj" />
    <ProjectReference Include="..\Acme.WorkerHost\Acme.WorkerHost.csproj" />
  </ItemGroup>
</Project>
```

La AppHost **no** es el despliegue de producción: allí API y worker se despliegan por separado (IIS, contenedor, Kubernetes) con la misma configuración (`01`). Como la base de datos local es nueva, aplica las migraciones con el mismo comando del pipeline (`03`); no actives migraciones al arrancar para "ahorrar" ese paso.

### 14.2 `Acme.ServiceDefaults`

```csharp
namespace Microsoft.Extensions.Hosting;

public static class ServiceDefaultsExtensions
{
    public static IHostApplicationBuilder AddServiceDefaults(this IHostApplicationBuilder builder)
    {
        builder.ConfigureOpenTelemetry();

        // The ONLY liveness check of the process. Do not add another one elsewhere.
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
            .WithMetrics(metrics => metrics
                .AddAspNetCoreInstrumentation()
                .AddHttpClientInstrumentation()
                .AddRuntimeInstrumentation())
            .WithTracing(tracing => tracing
                .AddAspNetCoreInstrumentation(o => o.Filter = ctx => !ctx.Request.Path.StartsWithSegments("/health"))
                .AddHttpClientInstrumentation());

        // Exporters are attached per environment by AddAcmeObservability() (01). ServiceDefaults owns only the
        // exporter-agnostic base pipeline.
        return builder;
    }
}
```

> `AddStandardResilienceHandler()` reintenta peticiones HTTP. En clientes que producen efectos externos desde el worker (ERP externo, gestor documental externo), los reintentos los gobierna el outbox: quita el handler en ese `HttpClient` (`RemoveAllResilienceHandlers()`, .NET 9+) o configúralo sin reintentos, para no duplicar envíos (`04`).

---

## 15. Configuración

### 15.1 `appsettings.json` del repositorio: sin secretos ni nombres de máquina

```json
{
  "Logging": { "LogLevel": { "Default": "Information", "Microsoft.AspNetCore": "Warning" } },
  "AllowedHosts": "*",
  "ConnectionStrings": { "Default": "" },
  "Authentication": { "Authority": "", "Audience": "" },
  "Auth": { "DevBypass": { "Enabled": false } },
  "FileStorage": { "StorageRoot": "" },
  "OpenApi": { "Enabled": true },
  "HealthChecks": { "Enabled": true, "DetailedResponseEnabled": false }
}
```

- Valores reales por entorno: variables de entorno (`ConnectionStrings__Default`, `Authentication__Authority`, `FileStorage__StorageRoot`), `dotnet user-secrets` en local, o el almacén de secretos de la plataforma. En desarrollo la AppHost inyecta la cadena de conexión.
- `appsettings.Production.json` solo con valores **no sensibles** (`OpenApi:Enabled=false`, niveles de log).
- AR-22 (opcional, `06`) recorre los `appsettings*.json` y falla si encuentra `Password=`, `Pwd=`, `AccountKey=`, `SharedAccessKey=` o un GUID en `Authentication`.

### 15.2 Validación al arrancar

Dos mecanismos complementarios:

| Qué | Dónde | Cuándo falla |
|---|---|---|
| Claves que se leen **antes** de `Build()` (cadena de conexión, autoridad/audiencia OIDC, salvo bypass de desarrollo) | `StartupConfigurationValidator.Validate(...)` (`01` §13.3) | Primera línea de `Program.cs` |
| Opciones consumidas vía `IOptions<T>` | `AddOptions<T>().BindConfiguration(...).ValidateDataAnnotations().ValidateOnStart()` donde se registran | Al arrancar el host, antes de aceptar peticiones |

Añade al validador de `01` esta comprobación, que convierte un despiste en un error de arranque:

```csharp
// Inside StartupConfigurationValidator.Validate, after the missing-keys check:
if (!environment.IsDevelopment() && configuration.GetValue<bool>("Auth:DevBypass:Enabled"))
{
    throw new InvalidOperationException(
        "Auth:DevBypass:Enabled is true outside the Development environment. Refusing to start.");
}
```

El worker tiene su propio `WorkerStartupConfigurationValidator` con solo `ConnectionStrings:Default`.

---

## 16. Cómo añadir un módulo nuevo

Ejemplo: módulo `Invoicing` que escribe facturas.

1. **Proyecto** `src/Modules/Invoicing/Acme.Modules.Invoicing.csproj` copiando el csproj de §3 (cambia `RootNamespace` e `InternalsVisibleTo`). Añádelo a la solución.
2. **Carpetas** `Domain/`, `Application/{Commands,Queries,Specifications}/`, `Infrastructure/Persistence/{Configurations}/`, `Api/{Requests}/`. Namespace = carpeta.
3. **Domain**: entidades con setters privados, fábrica y métodos de intención; `IAuditable`/`ISoftDeletable` si la tabla tiene esas columnas.
4. **Infrastructure**: `InvoicingDbContext` (constructor solo con options; un `DbSet` público por raíz de agregado), `InvoicingSchema.ConfigureInvoicingSchema()` con esquema `"invoicing"`, `AddInvoicingInfrastructure()` con `AddWritableDbContext<InvoicingDbContext>()` (+ `modelBuilder.ApplyOutboxProducer()` y `OutboxProducerContext` si tiene efectos externos).
5. **Application**: un caso de uso por carpeta (mensaje + validador + handler [+ spec]); `InvoicingErrors`; `AddInvoicingApplication()` con `AddRequestHandlers(...)`; orchestrators solo si hacen falta (`07`).
6. **Api**: `InvoicingModule : IModule, IModulePersistence[, IProvidesAuthorizationPolicies]` con `WritableDbContexts => [typeof(InvoicingDbContext)]`; endpoints según §8.3.
7. **Catálogo**: `new InvoicingModule()` en `AcmeModules.All` y el `ProjectReference` en `Acme.Api.csproj` (y en `AcmeWorkerModules.All` + `Acme.WorkerHost.csproj` si es `IWorkerModule`). **Nada más en los hosts.**
8. **Datos de otro módulo**: si `Invoicing` necesita pedidos, un puerto de lectura en `Acme.Shared.Contracts.Ports.Orders` implementado por `Orders` (`[ProvidedPort]`), o un `ReadOnlyDbContext` propio con un tipo de proyección distinto (`03` §9). Nunca una referencia de proyecto entre módulos.
9. **Worker** (si hay efectos externos): implementa `IWorkerModule` y registra sus handlers de outbox (`04`).
10. **Migraciones**: aplica `ConfigureInvoicingSchema()` en el contexto de diseño y genera la migración (`03`). Nada de migrar al arrancar.
11. **Permisos**: alta de los códigos nuevos (`invoicing.read`, `invoicing.write`) en el almacén de identidad de cada entorno (script de datos).
12. **Tests**: `tests/Acme.Modules.Invoicing.Tests`. Los tests de arquitectura **no se tocan**: recorren `AcmeModules` y cubren el módulo automáticamente; AR-19 falla si olvidaste el paso 7.

---

## Checklist de implementación

- [ ] `IModule` (01) + `IModulePersistence` en `Acme.Shared.Api`; `IWorkerModule` en `Acme.Shared.Application` (Nivel 3).
- [ ] `AcmeModules.All` en `Acme.Api` como **única** lista de módulos de la API (y `AcmeWorkerModules.All` en el worker); los tests derivan de ellas.
- [ ] Un proyecto por módulo, carpetas por capa, namespace = carpeta, `InternalsVisibleTo` para su proyecto de tests.
- [ ] Entidades con setters privados, fábrica, métodos de intención; sin EF/ASP.NET en Domain.
- [ ] Cada comando con validador; handlers `internal sealed`; errores en `<Modulo>Errors`; nadie llama a `SaveChanges` fuera del pipeline.
- [ ] Queries con specifications de proyección; las de modificación cargan con `IRepository<T>` (tracking).
- [ ] Un `DbContext` por módulo que escribe: esquema propio, constructor solo con options, `DbSet` solo para raíces que escribe, `ApplyOutboxProducer()` si produce efectos, `ApplySoftDeleteQueryFilters()` al final.
- [ ] El módulo registra su contexto con `AddWritableDbContext`; el host deriva `AddEfPersistence`/`AddSqlExecutors`/`AddOutboxProducer` de `IModulePersistence`.
- [ ] Endpoints: proyectan, `ISender.SendAsync`, `ToHttpResult()`, `WithName`, `ProducesResult`, `RequireAuthorization`.
- [ ] Políticas declaradas como datos y agregadas en una llamada en el host.
- [ ] Puertos compartidos en `Acme.Shared.Contracts`, marcados `[ProvidedPort]`; ningún módulo referencia otro.
- [ ] Contextos de solo lectura derivan de `ReadOnlyDbContext`, con `ExcludeFromMigrations()` en tablas ajenas.
- [ ] `Program.cs` delgado que delega en `AddAcmeApi(...)`; middleware en el orden de §12.2.
- [ ] WorkerHost delgado: solo health endpoints; handlers aportados por `IWorkerModule`.
- [ ] AppHost con `WithReference` + `WaitFor`; nombre del recurso = nombre de la cadena de conexión.
- [ ] `appsettings.json` sin secretos ni nombres de máquina; opciones con `ValidateOnStart()`; validador para lo previo a `Build()`; bypass de desarrollo prohibido fuera de Development.
- [ ] Una sola comprobación de vida (`self`); readiness con la base de datos.
- [ ] Sin migraciones al arrancar.

## Errores a evitar

- **Registrar `IReadRepository<>` como genérico abierto en cada módulo.** El último registro gana: en cuanto hay dos módulos, todos los repositorios apuntan al `DbContext` del último, sin error. Registros cerrados por entidad que fallan si se duplican.
- **Listas de módulos copiadas** en el host, en cada test de arquitectura y en el worker. Se desincronizan al añadir un módulo y los tests dejan de cubrirlo sin avisar. Una lista (`AcmeModules.All`) y un test que la compare con los proyectos en disco.
- **Cableado por módulo en `Program.cs`** (`AddSqlExecutors<XDbContext>()`, `AddOutboxProducer<XDbContext>("X")`) con el nombre del módulo repetido como string. Se olvida al añadir módulos; derívalo de declaraciones del módulo.
- **Puerto de un módulo compartido dentro del propio módulo** cuando ya tiene consumidores externos: obliga a referenciar el módulo proveedor y rompe "ningún módulo referencia otro".
- **Secretos y nombres de máquina en `appsettings.json`** (servidor SQL de un portátil, ids reales de tenant/cliente OIDC, URLs internas, rutas `C:\`). Placeholders vacíos + variables de entorno/user-secrets.
- **`[Required]` en opciones sin `ValidateDataAnnotations().ValidateOnStart()`**: nunca se valida.
- **Namespace distinto de la carpeta** (todo `Application.X` plano con subcarpetas): confunde y los analizadores lo marcan.
- **`column.ToUpper()` dentro de un `Where`**: la consulta deja de usar el índice. Normaliza al escribir o usa collation insensible.
- **Adaptador de ficheros sin validar la clave**: un `..` escribe fuera de la raíz. Valida segmentos y comprueba la ruta resuelta.
- **Escribir el fichero directamente en su ruta final**: un lector concurrente ve un fichero a medias. Temporal + mover.
- **Dos comprobaciones de vida** (ServiceDefaults y extensiones compartidas). Deja una.
- **AppHost sin `WaitFor`/`WithReference`** y "el worker debe arrancar con la API" solo como comentario.
- **Propiedades o comentarios que ya no son verdad** (una propiedad estática `ApplicationAssembly` que nadie usa, "ningún módulo implementa X todavía" cuando uno ya lo hace).
- **Endpoints sintéticos de ejemplo en producción** "hasta que llegue la superficie real". Bórralos o ponlos detrás de un flag de entorno.
- **Tests que reconstruyen el pipeline en lugar de leer el del host**: siguen en verde aunque alguien cambie el orden en `Program.cs`. Por eso el registro vive en `AddAcmeApi`.
