# 07 · Orchestrators (coordinadores de flujo)

Patrón **opcional** para organizar flujos de aplicación con varios pasos dentro de un módulo. Sustituye a "un comando que despacha otro comando", que en esta arquitectura rompe el commit único del `TransactionBehavior`.

Léelo cuando un handler empiece a crecer con varios pasos, cuando dos comandos (o un comando y un worker) necesiten la misma lógica, o cuando haya que sincronizar colecciones (qué añadir, qué cambiar, qué quitar).

**Nivel de adopción:** Nivel 1 (base), opcional. Se puede usar desde el primer día, pero solo donde aporta.

## Contenido

1. [Qué es y qué no es](#1-qué-es-y-qué-no-es)
2. [Por qué existe: el problema de los comandos anidados](#2-por-qué-existe-el-problema-de-los-comandos-anidados)
3. [Reglas](#3-reglas)
4. [Cuándo usarlo y cuándo no](#4-cuándo-usarlo-y-cuándo-no)
5. [Estructura de carpetas y nombres](#5-estructura-de-carpetas-y-nombres)
6. [Ejemplo completo: alta o actualización de un pedido con sus líneas](#6-ejemplo-completo)
7. [Orchestrators que se componen](#7-orchestrators-que-se-componen)
8. [Funciones puras para el cálculo](#8-funciones-puras-para-el-cálculo)
9. [Uso desde un worker](#9-uso-desde-un-worker)
10. [Registro en DI](#10-registro-en-di)
11. [Tests](#11-tests)
12. [Reglas de arquitectura para orchestrators](#12-reglas-de-arquitectura)
13. [Checklist de implementación](#checklist-de-implementación)
14. [Errores a evitar](#errores-a-evitar)

---

## 1. Qué es y qué no es

Un **orchestrator** es un servicio de la capa Application de un módulo que **coordina una operación de varios pasos**: carga lo que necesita, decide, delega en entidades, repositorios u otros orchestrators y devuelve un `Result`.

| Es | No es |
|---|---|
| Un coordinador de un flujo concreto (`UpsertOrderOrchestrator`, `SyncOrderLinesOrchestrator`) | Un "servicio de entidad" genérico (`OrderService` con 40 métodos) |
| Código de aplicación: orden de pasos, carga, delegación | El sitio de las reglas de negocio de una entidad (eso va en la entidad) |
| Reutilizable por varios handlers y workers del **mismo módulo** | Un puente entre módulos (para eso: puertos o outbox, ver `01-arquitectura-y-modulos.md` y `04-outbox-e-idempotencia.md`) |
| Algo que deja cambios en el change tracker | Algo que guarda, abre transacciones o despacha comandos |

El handler se queda fino: traduce la petición, añade contexto (usuario, región, telemetría) y llama al orchestrator.

```
Endpoint ──► Dispatcher ──► [Observability → Validation → Authorization → Idempotency → Transaction → OutboxEnqueue] ──► Handler
                                                                                                                         │
                                                                                                            UpsertOrderOrchestrator
                                                                                                              ├─ IRepository<Order>
                                                                                                              └─ SyncOrderLinesOrchestrator
                                                                                                                   └─ OrderLinesDiff (puro)
```

---

## 2. Por qué existe: el problema de los comandos anidados

En esta arquitectura **el `TransactionBehavior` es quien guarda** (`SaveChangesAsync` de cada unidad de trabajo) y solo si el handler devuelve un `Result` correcto (ver `02-dispatcher-y-pipeline.md`).

Si un handler despacha otro comando:

1. El comando interior pasa por todo el pipeline, incluido **su propio** `TransactionBehavior`.
2. Al terminar bien, ese behavior guarda **todo lo que hay en el change tracker**, incluidos los cambios a medias del comando exterior.
3. Si después el exterior devuelve un `Result` fallido o lanza, sus cambios parciales **ya están guardados**. La operación deja de ser atómica.

Además se ejecutan dos veces la validación, la autorización y la idempotencia, y la telemetría muestra dos operaciones donde el negocio ve una.

**Solución:** la lógica que comparten varios comandos se saca a un orchestrator. Los dos handlers lo llaman directamente, todo ocurre dentro de **un único** paso por el pipeline y se guarda una sola vez.

---

## 3. Reglas

| ID | Regla | Por qué |
|---|---|---|
| ORC-1 | **Nunca guarda.** No llama a `SaveChangesAsync`, `IUnitOfWork.CommitAsync`, ni abre transacciones. | El commit único es del pipeline. Si un orchestrator guarda, rompe la atomicidad y la idempotencia. |
| ORC-2 | **Nunca despacha comandos ni queries** (`ISender`/`IDispatcher` prohibidos como dependencia). | Es justo el problema que viene a resolver (§2). |
| ORC-3 | **Devuelve `Result` / `Result<T>`** para fallos de negocio. Las excepciones quedan para lo inesperado. | El `TransactionBehavior` decide guardar o no según el `Result`. |
| ORC-4 | **Vive en la capa Application de su módulo** y solo usa repositorios, puertos y entidades **de ese módulo**. | Un escritor por tabla y módulos aislados (R-002, ver `01-arquitectura-y-modulos.md`). Lo que cruza módulos va por puertos de lectura o por outbox. |
| ORC-5 | **Las reglas de una entidad van en la entidad** (`order.ChangeShippingAddress(...)`), no en el orchestrator. | Evita modelos anémicos y que la misma regla se duplique en varios orchestrators. |
| ORC-6 | **Los cálculos van en funciones puras** (estáticas, sin I/O). | Se prueban sin base de datos ni dobles. |
| ORC-7 | **Carga con seguimiento** lo que va a modificar (`GetByIdForUpdateAsync` / specification con tracking). | Cargar sin seguimiento y luego `Update()` marca todo el grafo como modificado. |
| ORC-8 | **Un orchestrator por flujo**, con un método público (o dos muy relacionados). | Evita el "servicio dios". |
| ORC-9 | **No conoce HTTP ni el contexto de la petición.** Recibe lo que necesita como parámetros (por ejemplo `callerId`). | Se puede llamar igual desde un handler, un worker o un test. |

---

## 4. Cuándo usarlo y cuándo no

| Caso | ¿Orchestrator? | Qué hacer |
|---|---|---|
| CRUD de una entidad (crear, renombrar, borrar) | ❌ | El handler usa el repositorio y la entidad directamente. |
| Flujo con varios pasos o varias entidades del mismo módulo (pedido + líneas + histórico) | ✅ | Un orchestrator por flujo. |
| La misma lógica la necesitan dos comandos, o un comando y un worker | ✅ | Sacarla a un orchestrator y llamarlo desde ambos. |
| Sincronizar una colección con lo que manda el cliente (añadir/actualizar/quitar) | ✅ | Orchestrator + diff puro (§8). |
| Coordinar dos módulos | ❌ | Puerto de lectura del otro módulo, o intención de outbox para el efecto (ver `04-outbox-e-idempotencia.md`). |
| Llamar a un sistema externo (ERP, gestor documental) | ❌ dentro del comando | Outbox + handler del worker. El orchestrator solo declara la intención. |
| Una regla que depende solo del estado de una entidad | ❌ | Método en la entidad. |

Regla práctica: **si el handler tiene más de un paso que cambia estado, o si vas a copiar su lógica en otro sitio, crea un orchestrator.** Si no, no.

---

## 5. Estructura de carpetas y nombres

Dentro del proyecto del módulo (ver estructura completa en `05-modulo-de-ejemplo-y-composicion.md`):

```
Acme.Modules.Orders/
├── Domain/
│   ├── Order.cs
│   └── OrderLine.cs
├── Application/
│   ├── Commands/
│   │   ├── UpsertOrder/
│   │   │   ├── UpsertOrderCommand.cs
│   │   │   ├── UpsertOrderValidator.cs
│   │   │   └── UpsertOrderHandler.cs
│   │   └── ImportOrders/
│   │       └── ImportOrdersHandler.cs          ← reutiliza el mismo orchestrator
│   └── Orchestrators/
│       ├── IUpsertOrderOrchestrator.cs
│       ├── UpsertOrderOrchestrator.cs
│       ├── ISyncOrderLinesOrchestrator.cs
│       ├── SyncOrderLinesOrchestrator.cs
│       └── OrderLinesDiff.cs                    ← funciones puras
├── Infrastructure/
└── Api/
```

Nombres:
- `<Verbo><Concepto>Orchestrator` con su interfaz `I<…>Orchestrator`: `UpsertOrderOrchestrator`, `SyncOrderLinesOrchestrator`, `ApproveOrderOrchestrator`.
- Método público asíncrono con verbo: `UpsertAsync`, `SyncAsync`, `ApproveAsync`.
- Las interfaces son `internal` al módulo si nadie de fuera las necesita (lo normal).

---

## 6. Ejemplo completo

Caso: un cliente envía un pedido con sus líneas. Si el pedido no existe se crea; si existe se actualizan los datos que han cambiado y se sincronizan las líneas.

### 6.1 Entidades (reglas en la entidad)

La versión canónica y completa de `Order` está en `05-modulo-de-ejemplo-y-composicion.md` (incluye `Number`, `Confirm()`, `Cancel()` y los campos de auditoría y soft delete de `03`). Aquí se muestra solo lo que usa el orchestrator:

```csharp
namespace Acme.Modules.Orders.Domain;

public sealed class Order : IAuditable, ISoftDeletable
{
    private readonly List<OrderLine> _lines = [];

    private Order() { } // EF

    public Guid Id { get; private set; }
    public string Number { get; private set; } = default!;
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
}

public sealed class OrderLine
{
    private OrderLine() { }

    public Guid Id { get; private set; }
    public Guid OrderId { get; private set; }
    public string Sku { get; private set; } = default!;
    public int Quantity { get; private set; }
    public decimal UnitPrice { get; private set; }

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

public enum OrderStatus { Draft, Pending, Confirmed, Cancelled }
```

### 6.2 Comando, validador y handler fino

```csharp
namespace Acme.Modules.Orders.Application.Commands.UpsertOrder;

public sealed record UpsertOrderCommand(
    string ExternalReference,
    string ShippingAddress,
    IReadOnlyList<OrderLineDto> Lines) : ICommand<Result<UpsertOrderResult>>;

public sealed record OrderLineDto(string Sku, int Quantity, decimal UnitPrice);

public sealed record UpsertOrderResult(Guid OrderId, bool Created);
```

```csharp
internal sealed class UpsertOrderValidator : IValidator<UpsertOrderCommand>
{
    public IEnumerable<ValidationFailure> Validate(UpsertOrderCommand command)
    {
        if (string.IsNullOrWhiteSpace(command.ExternalReference))
            yield return new(nameof(command.ExternalReference), "External reference is required.");
        if (command.Lines.Count == 0)
            yield return new(nameof(command.Lines), "An order needs at least one line.");
        if (command.Lines.GroupBy(l => l.Sku, StringComparer.OrdinalIgnoreCase).Any(g => g.Count() > 1))
            yield return new(nameof(command.Lines), "Each SKU can appear only once.");
        foreach (var (line, i) in command.Lines.Select((l, i) => (l, i)))
            if (line.Quantity <= 0)
                yield return new($"{nameof(command.Lines)}[{i}].{nameof(line.Quantity)}", "Quantity must be positive.");
    }
}
```

> La forma exacta de `IValidator<T>` y `ValidationFailure` está en `02-dispatcher-y-pipeline.md`. Si el proyecto usa FluentValidation, el validador se escribe con su sintaxis; el orchestrator no cambia.

```csharp
internal sealed class UpsertOrderHandler(
    IUpsertOrderOrchestrator orchestrator,
    ICurrentUser currentUser) : ICommandHandler<UpsertOrderCommand, Result<UpsertOrderResult>>
{
    public Task<Result<UpsertOrderResult>> HandleAsync(UpsertOrderCommand command, CancellationToken ct)
        => orchestrator.UpsertAsync(command, currentUser.UserId, ct);
}
```

El handler no tiene lógica: obtiene el usuario del contexto y delega. La telemetría y los logs los pone el `ObservabilityBehavior`.

### 6.3 Orchestrator principal

```csharp
namespace Acme.Modules.Orders.Application.Orchestrators;

internal interface IUpsertOrderOrchestrator
{
    Task<Result<UpsertOrderResult>> UpsertAsync(UpsertOrderCommand command, string customerId, CancellationToken ct);
}

internal sealed class UpsertOrderOrchestrator(
    IRepository<Order> orders,
    ISyncOrderLinesOrchestrator syncLines) : IUpsertOrderOrchestrator
{
    public async Task<Result<UpsertOrderResult>> UpsertAsync(
        UpsertOrderCommand command, string customerId, CancellationToken ct)
    {
        // ORC-7: load WITH tracking, including the lines we are going to sync.
        var order = await orders.FirstOrDefaultAsync(
            new OrderByExternalReferenceForUpdateSpec(command.ExternalReference, customerId), ct);

        var created = order is null;
        if (created)
        {
            order = Order.Create(command.ExternalReference, customerId, command.ShippingAddress);
            orders.Add(order);
        }
        else if (!order!.CanBeEdited)
        {
            return OrderErrors.NotEditable(order.Id, order.Status); // business failure → no commit
        }
        else
        {
            order.UpdateDetails(command.ShippingAddress); // rule lives in the entity
        }

        var sync = syncLines.Sync(order, command.Lines);
        if (sync.IsFailure) return sync.Error;

        // ORC-1: no SaveChanges here. TransactionBehavior commits once if the result is a success.
        return new UpsertOrderResult(order.Id, created);
    }
}
```

`OrderErrors` agrupa los errores del módulo (ver `02-dispatcher-y-pipeline.md` para `Error` y sus tipos):

```csharp
internal static class OrderErrors
{
    public static Error NotEditable(Guid orderId, OrderStatus status) => Error.Conflict(
        "orders.not_editable", $"Order {orderId} cannot be edited in status {status}.");

    public static Error DuplicatedSku(string sku) => Error.Validation(
        "orders.duplicated_sku", $"SKU '{sku}' appears more than once.", member: "Lines");
}
```

Specification con seguimiento (ver `03-persistencia-y-unit-of-work.md` para la base de specifications):

```csharp
internal sealed class OrderByExternalReferenceForUpdateSpec : SingleResultSpecification<Order>
{
    public OrderByExternalReferenceForUpdateSpec(string externalReference, string customerId)
    {
        Query.Where(o => o.ExternalReference == externalReference && o.CustomerId == customerId)
             .Include(o => o.Lines)
             .AsTracking();
    }
}
```

---

## 7. Orchestrators que se componen

`SyncOrderLinesOrchestrator` lo usan el upsert y también la importación masiva. No toca la base de datos: trabaja sobre el agregado ya cargado.

```csharp
namespace Acme.Modules.Orders.Application.Orchestrators;

internal interface ISyncOrderLinesOrchestrator
{
    Result Sync(Order order, IReadOnlyList<OrderLineDto> requested);
}

internal sealed class SyncOrderLinesOrchestrator : ISyncOrderLinesOrchestrator
{
    public Result Sync(Order order, IReadOnlyList<OrderLineDto> requested)
    {
        var diff = OrderLinesDiff.Compute(order.Lines, requested);
        if (diff.DuplicatedSku is { } sku) return OrderErrors.DuplicatedSku(sku);

        foreach (var line in diff.ToRemove) order.RemoveLine(line);
        foreach (var (line, dto) in diff.ToUpdate) line.Apply(dto.Quantity, dto.UnitPrice);
        foreach (var dto in diff.ToAdd) order.AddLine(dto.Sku, dto.Quantity, dto.UnitPrice);

        return Result.Success();
    }
}
```

Si el sync necesitara datos de otra tabla del mismo módulo, recibiría su repositorio por constructor y sería `async`. Lo que **no** hace nunca es guardar.

Composición permitida:
- Handler → orchestrator ✅
- Orchestrator → orchestrator del mismo módulo ✅ (sin ciclos)
- Worker (handler de mensaje de outbox) → orchestrator del módulo dueño ✅ (§9)
- Orchestrator → `ISender.SendAsync(...)` ❌ (ORC-2)
- Orchestrator → repositorio de otro módulo ❌ (ORC-4)

---

## 8. Funciones puras para el cálculo

La parte de "qué hay que cambiar" se aísla en una función sin dependencias. Es lo más fácil de probar y lo que más bugs suele tener.

```csharp
namespace Acme.Modules.Orders.Application.Orchestrators;

internal static class OrderLinesDiff
{
    public sealed record Changes(
        IReadOnlyList<OrderLineDto> ToAdd,
        IReadOnlyList<(OrderLine Line, OrderLineDto Requested)> ToUpdate,
        IReadOnlyList<OrderLine> ToRemove,
        string? DuplicatedSku);

    public static Changes Compute(IEnumerable<OrderLine> current, IEnumerable<OrderLineDto>? requested)
    {
        var requestedList = (requested ?? []).ToList();

        var duplicated = requestedList
            .GroupBy(r => r.Sku, StringComparer.OrdinalIgnoreCase)
            .FirstOrDefault(g => g.Count() > 1)?.Key;
        if (duplicated is not null) return new([], [], [], duplicated);

        var currentBySku = current.ToDictionary(l => l.Sku, StringComparer.OrdinalIgnoreCase);
        var requestedBySku = requestedList.ToDictionary(r => r.Sku, StringComparer.OrdinalIgnoreCase);

        var toAdd = requestedList.Where(r => !currentBySku.ContainsKey(r.Sku)).ToList();

        var toUpdate = currentBySku.Values
            .Where(l => requestedBySku.TryGetValue(l.Sku, out var r)
                        && (l.Quantity != r.Quantity || l.UnitPrice != r.UnitPrice))
            .Select(l => (l, requestedBySku[l.Sku]))
            .ToList();

        var toRemove = currentBySku.Values.Where(l => !requestedBySku.ContainsKey(l.Sku)).ToList();

        return new(toAdd, toUpdate, toRemove, null);
    }
}
```

Fíjate en que `ToUpdate` solo incluye lo que **realmente** cambia: así EF solo genera `UPDATE` para esas filas y la auditoría (`UpdatedAt`) no se ensucia.

---

## 9. Uso desde un worker

Un handler de mensajes del outbox (ver `04-outbox-e-idempotencia.md`) puede reutilizar el mismo orchestrator. El worker tiene su propio scope y su propia unidad de trabajo: después de llamar al orchestrator, **el worker es quien guarda** (igual que el `TransactionBehavior` en la API).

```csharp
internal sealed class OrdersImportedMessageHandler(
    IUpsertOrderOrchestrator orchestrator,
    [FromKeyedServices(typeof(OrdersDbContext))] IUnitOfWork unitOfWork)
    : IOutboxMessageHandler<OrdersImportedMessage>
{
    public async Task<OutboxHandlingResult> HandleAsync(OrdersImportedMessage message, CancellationToken ct)
    {
        foreach (var order in message.Orders)
        {
            var result = await orchestrator.UpsertAsync(order.ToCommand(), message.CustomerId, ct);
            if (result.IsFailure) return OutboxHandlingResult.Park(result.Error.Message); // no reintentar un fallo de negocio
        }

        await unitOfWork.SaveChangesAsync(ct);
        return OutboxHandlingResult.Done();
    }
}
```

> Los nombres exactos de `IOutboxMessageHandler<T>` y `OutboxHandlingResult` están en `04-outbox-e-idempotencia.md`. Aquí lo importante es que el orchestrator es el mismo y no sabe desde dónde lo llaman.

---

## 10. Registro en DI

En la extensión de registro del módulo (ver `05-modulo-de-ejemplo-y-composicion.md`). Scoped, porque dependen de repositorios Scoped:

```csharp
internal static class OrdersApplicationRegistration
{
    public static IServiceCollection AddOrdersApplication(this IServiceCollection services)
    {
        services.AddScoped<IUpsertOrderOrchestrator, UpsertOrderOrchestrator>();
        services.AddScoped<ISyncOrderLinesOrchestrator, SyncOrderLinesOrchestrator>();
        return services;
    }
}
```

Si hay muchos, se pueden registrar por convención (todas las clases `*Orchestrator` del ensamblado del módulo contra su interfaz) con el mismo escaneo que usa el dispatcher para los handlers.

---

## 11. Tests

Tres niveles, de más barato a más caro:

**a) Funciones puras** (la mayoría de casos):

```csharp
public sealed class OrderLinesDiffTests
{
    [Fact]
    public void Computes_adds_updates_and_removals_ignoring_case()
    {
        var order = Order.Create("EXT-1", "c-1", "Street 1");
        var keep = order.AddLine("SKU-A", 1, 10m);
        var change = order.AddLine("SKU-B", 1, 10m);
        var drop = order.AddLine("SKU-C", 1, 10m);

        var diff = OrderLinesDiff.Compute(order.Lines,
        [
            new("sku-a", 1, 10m),   // same → not updated
            new("SKU-B", 5, 10m),   // quantity changed
            new("SKU-D", 2, 7m),    // new
        ]);

        diff.ToAdd.Should().ContainSingle(d => d.Sku == "SKU-D");
        diff.ToUpdate.Should().ContainSingle(u => u.Line == change);
        diff.ToRemove.Should().ContainSingle().Which.Should().Be(drop);
        diff.DuplicatedSku.Should().BeNull();
    }

    [Fact]
    public void Reports_duplicated_sku()
        => OrderLinesDiff.Compute([], [new("A", 1, 1m), new("a", 2, 1m)]).DuplicatedSku.Should().Be("A");
}
```

**b) Orchestrator con repositorio en memoria** (dobles escritos a mano, como en `06-testing-y-reglas-de-arquitectura.md`): comprueba el flujo (crea si no existe, rechaza si no es editable, nunca llama a guardar).

```csharp
[Fact]
public async Task Rejects_non_editable_order_without_touching_lines()
{
    var existing = Order.Create("EXT-1", "c-1", "Street 1");
    existing.AddLine("SKU-A", 1, 10m);
    existing.Confirm(); // moves to Confirmed
    var repo = new InMemoryRepository<Order>(existing);
    var sut = new UpsertOrderOrchestrator(repo, new SyncOrderLinesOrchestrator());

    var result = await sut.UpsertAsync(new("EXT-1", "Street 2", [new("SKU-B", 1, 1m)]), "c-1", default);

    result.IsFailure.Should().BeTrue();
    result.Error.Code.Should().Be("orders.not_editable");
    existing.Lines.Should().ContainSingle(l => l.Sku == "SKU-A");
    repo.SaveCalls.Should().Be(0); // ORC-1
}
```

**c) Integración por el pipeline** (base de datos real con Testcontainers): envía `UpsertOrderCommand` por el dispatcher y comprueba que el pedido y sus líneas quedan guardados juntos, y que con un fallo de negocio no queda nada. Ver `06-testing-y-reglas-de-arquitectura.md`.

---

## 12. Reglas de arquitectura

Añadir a los tests de arquitectura (ver `06-testing-y-reglas-de-arquitectura.md` para la base):

```csharp
public sealed class OrchestratorRules
{
    private static IEnumerable<Type> Orchestrators() =>
        ModuleAssemblies.All
            .SelectMany(a => a.GetTypes())
            .Where(t => t is { IsClass: true, IsAbstract: false } && t.Name.EndsWith("Orchestrator", StringComparison.Ordinal));

    [Fact]
    public void Orchestrators_do_not_depend_on_the_dispatcher_or_unit_of_work()
    {
        var forbidden = new[] { typeof(ISender), typeof(IDispatcher), typeof(IUnitOfWork) };

        var offenders = Orchestrators()
            .Where(t => t.GetConstructors()
                .SelectMany(c => c.GetParameters())
                .Any(p => forbidden.Contains(p.ParameterType)))
            .Select(t => t.FullName);

        offenders.Should().BeEmpty("orchestrators never save or dispatch (ORC-1, ORC-2)");
    }

    [Fact]
    public void Orchestrators_only_use_repositories_of_their_own_module()
    {
        var offenders =
            from t in Orchestrators()
            let module = ModuleAssemblies.ModuleOf(t)
            from p in t.GetConstructors().SelectMany(c => c.GetParameters())
            where p.ParameterType.IsGenericType
               && (p.ParameterType.GetGenericTypeDefinition() == typeof(IRepository<>)
                   || p.ParameterType.GetGenericTypeDefinition() == typeof(IReadRepository<>))
            let entity = p.ParameterType.GetGenericArguments()[0]
            where ModuleAssemblies.ModuleOf(entity) != module
            select $"{t.FullName} → {entity.FullName}";

        offenders.Should().BeEmpty("cross-module access goes through ports or outbox (ORC-4)");
    }
}
```

`ModuleAssemblies` es el helper de los tests de arquitectura que lista los ensamblados de módulos y dice a qué módulo pertenece un tipo.

---

## Checklist de implementación

- [ ] El flujo tiene más de un paso que cambia estado, o su lógica se reutiliza. Si no, no crear orchestrator.
- [ ] Interfaz + implementación `internal` en `Application/Orchestrators/` del módulo.
- [ ] Recibe por constructor solo repositorios/puertos de su módulo y otros orchestrators del módulo.
- [ ] No recibe `ISender`, `IDispatcher`, `IUnitOfWork` ni `DbContext`.
- [ ] Devuelve `Result`/`Result<T>`; los errores de negocio están en `<Modulo>Errors`.
- [ ] Carga con seguimiento lo que modifica.
- [ ] Las reglas de cada entidad están en la entidad; el cálculo de diferencias en una función pura.
- [ ] Registrado Scoped en la extensión del módulo.
- [ ] Tests de la función pura + test del orchestrator con dobles + un test de integración por el pipeline.
- [ ] Reglas de arquitectura ORC-1/2/4 añadidas.

## Errores a evitar

- **Despachar un comando desde un handler** para reutilizar lógica. El `TransactionBehavior` del interior guarda los cambios a medias del exterior. Usa un orchestrator.
- **Guardar dentro del orchestrator** "para obtener el Id". Genera el Id en la entidad (`Guid.CreateVersion7()`) y deja el guardado al pipeline.
- **Cargar sin seguimiento y llamar a `Update()`**: marca todo el grafo como modificado (incluidas colecciones) y genera `UPDATE` innecesarios o conflictos.
- **Comparar propiedades sueltas en el orchestrator** (`if (order.X != dto.X) order.X = dto.X`). Las asignaciones van en métodos de la entidad que devuelven si hubo cambio.
- **Diccionarios por nombre sin controlar duplicados**: `ToDictionary` lanza si el cliente envía dos claves iguales. Valida o detecta duplicados antes (como `OrderLinesDiff`).
- **Orchestrator "servicio dios"**: si tiene más de dos métodos públicos o más de 5-6 dependencias, divídelo por flujo.
- **Lanzar excepciones para fallos de negocio**: el cliente recibe un 500 o un mensaje genérico, y la idempotencia no guarda una respuesta reproducible.
