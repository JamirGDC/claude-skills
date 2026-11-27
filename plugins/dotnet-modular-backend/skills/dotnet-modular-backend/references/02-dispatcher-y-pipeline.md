# 02 · Dispatcher propio y pipeline de behaviors

Este fichero explica cómo se despacha cada operación de la aplicación sin MediatR. Cubre los contratos de mensajes y handlers, el mediador propio (`Dispatcher`), el tipo `Result` y la cadena de behaviors (observabilidad, validación, autorización, idempotencia, transacción y outbox), con su orden y el motivo de ese orden. También trata el contexto de petición y el usuario actual.

Léelo al montar la base de una solución nueva (pasos 2 y 3 de `08-adopcion-y-migracion.md`), al escribir el primer endpoint que cambia estado, al añadir un behavior, o cuando no entiendas por qué un comando no se ha guardado.

**Nivel de adopción:** el dispatcher, `Result` y los behaviors Observability, Validation, Authorization y Transaction son **Nivel 1 – Base**. Las políticas que aporta cada módulo son **Nivel 2 – Módulos**. Idempotency y OutboxEnqueue son **Nivel 3 – Avanzado**: aquí solo se explica cómo se enchufan al pipeline; el detalle está en `04-outbox-e-idempotencia.md`.

## Contenido

1. [Por qué un mediador propio](#1-por-qué-un-mediador-propio)
2. [Reglas que gobierna este fichero](#2-reglas-que-gobierna-este-fichero)
3. [Contratos: mensajes, handlers, behaviors](#3-contratos-mensajes-handlers-behaviors)
4. [El Dispatcher](#4-el-dispatcher)
5. [Registro por escaneo de ensamblados](#5-registro-por-escaneo-de-ensamblados)
6. [Result, Error y ErrorType](#6-result-error-y-errortype)
7. [El pipeline: orden canónico y por qué](#7-el-pipeline-orden-canónico-y-por-qué)
8. [ObservabilityPipelineBehavior](#8-observabilitypipelinebehavior)
9. [Validación](#9-validación)
10. [Autorización](#10-autorización)
11. [Contexto de petición y usuario actual](#11-contexto-de-petición-y-usuario-actual)
12. [IdempotencyBehavior (enchufe)](#12-idempotencybehavior-enchufe)
13. [TransactionBehavior](#13-transactionbehavior)
14. [OutboxEnqueueBehavior: intents como datos](#14-outboxenqueuebehavior-intents-como-datos)
15. [Un comando nunca despacha otro comando](#15-un-comando-nunca-despacha-otro-comando)
16. [Uso desde un endpoint](#16-uso-desde-un-endpoint)
17. [Tests](#17-tests)
18. [Checklist de implementación](#checklist-de-implementación)
19. [Errores a evitar](#errores-a-evitar)

---

## 1. Por qué un mediador propio

**Decisión (ADR-0005):** la aplicación usa handlers explícitos de comando y de query, coordinados por un dispatcher y envueltos por behaviors transversales. La arquitectura es el patrón (un handler por operación y un pipeline común), no la librería.

**Por qué no MediatR:** desde 2025, MediatR (v13 en adelante) tiene licencia comercial. Las versiones anteriores siguen siendo Apache 2.0, pero ya no se mantienen. Lo que necesitamos es solo `Send` más behaviors, y eso son unas 150 líneas propias, sin dependencias y fáciles de probar. Por el mismo motivo los tests usan AwesomeAssertions en vez de FluentAssertions 8+.

**Alternativas descartadas:**

| Alternativa | Por qué no |
|---|---|
| Servicios de aplicación con un método por operación | No hay un punto único donde aplicar transacción, validación y telemetría, así que se acaba repitiendo código o usando clases base. |
| MediatR con licencia | Coste y dependencia de un tercero para una pieza muy pequeña. |
| Decoradores con Scrutor | Hay que registrar un decorador por cada interfaz de handler, el orden depende del orden de `Decorate` y no hay un `next` común para comandos y queries. |

**Qué incluye el mediador:** solo `Send` (una petición va a un único handler), behaviors ordenados y escaneo de handlers. **No** incluye notificaciones (`Publish`) ni streaming. Los módulos se comunican por puertos o por outbox (ver `01-arquitectura-y-modulos.md` y `04-outbox-e-idempotencia.md`), no por eventos en memoria. Los eventos de dominio en proceso quedan fuera a propósito: si aparece un caso real, se decide en un ADR nuevo.

Los slices (endpoints y handlers) solo dependen de los contratos (`ISender`, `ICommand`, ...). La clase `Dispatcher` puede cambiar sin tocar ningún slice.

---

## 2. Reglas que gobierna este fichero

| ID | Qué dice | Por qué | Cómo se hace cumplir |
|---|---|---|---|
| R-006 | Toda operación HTTP que cambia estado se despacha como comando por `ISender`, y cada lectura como query. Ningún endpoint llama directamente a repositorios ni a servicios. | Así la transacción, la validación, la autorización y la telemetría se aplican siempre, sin depender de que cada endpoint se acuerde. | Un test de arquitectura comprueba que la capa `Api` de los módulos no referencia repositorios ni `DbContext` (ver `06-testing-y-reglas-de-arquitectura.md`), y se revisa en code review. |
| R-007 | El mapeo de `Result` a HTTP y de excepción a HTTP vive solo en `Acme.Shared.Api`. | El cliente recibe un único contrato de errores. Si cada endpoint mapeara a su manera, el cliente no podría interpretarlos. | Los endpoints solo llaman a `result.ToHttpResult()` (definido en `01-arquitectura-y-modulos.md` §11). |
| R-009 | Cada petición lleva un `X-Correlation-Id` que aparece en las trazas, en los logs y en la respuesta. | Permite seguir una operación de punta a punta. | Lo garantizan el middleware de correlación y `ObservabilityPipelineBehavior`. |
| R-012 | Los efectos externos que ocurren después del commit se guardan en el outbox dentro de la misma transacción. Los handlers los declaran como datos. | Si el commit falla, no se envía nada; si el envío falla, se reintenta. | `OutboxEnqueueBehavior` es el único que escribe en el outbox desde un comando, y un test de arquitectura lo comprueba. |
| R-013 | Los comandos que el cliente puede reintentar (`IReplayableCommand`) llevan un `OperationId` y se deduplican antes de cambiar nada. | Un reintento no debe duplicar el efecto. | `IdempotencyBehavior` se ejecuta antes que `TransactionBehavior`, y un test comprueba ese orden. |
| R-017 | La autorización de negocio se decide en el borde HTTP con políticas con nombre. El behavior de autorización es explícito y solo actúa sobre las peticiones marcadas. | La identidad se resuelve en HTTP. En la capa de aplicación solo hace falta para caminos que no pasan por HTTP. | Lo cubren los tests de políticas y el test del behavior. |

ADRs citados: **ADR-0004** (contrato API y errores), **ADR-0005** (flujo de aplicación: handlers, Result y pipeline), **ADR-0006** (observabilidad), **ADR-0007** (autenticación y autorización), **ADR-0010** (outbox), **ADR-0012** (idempotencia y replay) y **ADR-0021** (contrato de errores que consume el cliente tipado).

---

## 3. Contratos: mensajes, handlers, behaviors

Proyecto `Acme.Shared.Application`, carpeta `Dispatch/`. Solo depende de `Acme.Shared.Contracts` y de `Microsoft.Extensions.DependencyInjection.Abstractions`.

### 3.1 Mensajes

```csharp
namespace Acme.Shared.Application.Dispatch;

/// <summary>Response marker for commands that return no value.</summary>
public readonly record struct Unit
{
    public static readonly Unit Value = default;
}

/// <summary>
/// A dispatchable request producing <typeparamref name="TResponse"/>.
/// Deliberately INVARIANT (no <c>out</c>): with a covariant TResponse,
/// <c>SendAsync&lt;object&gt;(query)</c> compiles but no handler matches at runtime.
/// </summary>
public interface IRequest<TResponse>;

/// <summary>Non-generic marker for every command (state mutation). Behaviors use it to tell
/// mutations from reads (transaction, outbox).</summary>
public interface IBaseCommand;

/// <summary>A state-mutating command with no return value (R-006).</summary>
public interface ICommand : IRequest<Unit>, IBaseCommand;

/// <summary>A state-mutating command returning <typeparamref name="TResponse"/> (R-006).
/// By convention TResponse is <c>Result</c> or <c>Result&lt;T&gt;</c>.</summary>
public interface ICommand<TResponse> : IRequest<TResponse>, IBaseCommand;

/// <summary>A read-only query. Queries never commit and are exempt from idempotency.</summary>
public interface IQuery<TResponse> : IRequest<TResponse>;
```

Regla: **cada tipo de petición implementa exactamente un `IRequest<T>`**. El dispatcher lo comprueba la primera vez que recibe ese tipo.

Los comandos reintentables (Nivel 3) añaden un marcador que fija el tipo de respuesta en tiempo de compilación:

```csharp
namespace Acme.Shared.Application.Dispatch;

using Acme.Shared.Contracts.Results;

/// <summary>A command the client may safely retry (R-013, ADR-0012). It carries a stable client key and
/// MUST return Result&lt;OperationSyncResult&gt;, enforced at compile time.</summary>
public interface IReplayableCommand : ICommand<Result<OperationSyncResult>>
{
    string OperationId { get; }
}
```

`OperationSyncResult` y el marcador de re-drive `IRedriveEligibleCommand` se explican en `04-outbox-e-idempotencia.md` (§4 y §8).

### 3.2 Handlers

```csharp
namespace Acme.Shared.Application.Dispatch;

/// <summary>Every handler reduces to this interface; it is the only one the dispatcher resolves.</summary>
public interface IRequestHandler<in TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    Task<TResponse> HandleAsync(TRequest request, CancellationToken cancellationToken);
}

public interface ICommandHandler<in TCommand> : IRequestHandler<TCommand, Unit>
    where TCommand : ICommand;

public interface ICommandHandler<in TCommand, TResponse> : IRequestHandler<TCommand, TResponse>
    where TCommand : ICommand<TResponse>;

public interface IQueryHandler<in TQuery, TResponse> : IRequestHandler<TQuery, TResponse>
    where TQuery : IQuery<TResponse>;
```

`ICommandHandler` e `IQueryHandler` sirven para que el autor declare la intención y para que el compilador impida emparejar un comando con un handler de query. En DI solo se registra `IRequestHandler<TRequest,TResponse>`.

### 3.3 Behaviors

```csharp
namespace Acme.Shared.Application.Dispatch;

/// <summary>Continuation that invokes the next behavior, or finally the handler.</summary>
public delegate Task<TResponse> RequestHandlerDelegate<TResponse>(CancellationToken cancellationToken);

/// <summary>A cross-cutting step wrapped around handler execution. The first registered is the outermost.</summary>
public interface IPipelineBehavior<in TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    Task<TResponse> HandleAsync(
        TRequest request,
        RequestHandlerDelegate<TResponse> next,
        CancellationToken cancellationToken);
}
```

`next` recibe un `CancellationToken`, de modo que un behavior puede pasar otro token hacia dentro (por ejemplo, uno con timeout).

### 3.4 El puerto de envío

```csharp
namespace Acme.Shared.Application.Dispatch;

/// <summary>Narrow port endpoints and workers depend on to send a command or query (R-006).</summary>
public interface ISender
{
    Task<TResponse> SendAsync<TResponse>(IRequest<TResponse> request, CancellationToken cancellationToken = default);

    Task SendAsync(ICommand command, CancellationToken cancellationToken = default);
}

/// <summary>The full mediator. Today it exposes the same surface as ISender; it is a separate name so the
/// mediator can grow without widening what slices see.</summary>
public interface IDispatcher : ISender;
```

Los endpoints inyectan `ISender`. Las dos interfaces apuntan a la misma instancia de `Dispatcher`. Ni los handlers ni los orchestrators pueden depender de ninguna de las dos (ver §15 y `07-orchestrators.md`).

---

## 4. El Dispatcher

Qué mejora respecto a una implementación ingenua basada en `MethodInfo.Invoke`:

- **Sin reflexión en cada llamada.** La primera vez que llega un tipo de petición se crea un `RequestExecutor<TRequest,TResponse>` genérico y se guarda en caché. A partir de ahí todas las llamadas son tipadas: no hay `MakeGenericType`, ni `object[]`, ni `Invoke` por petición.
- **Pilas de llamadas intactas.** Como no se usa `Invoke`, las excepciones llegan con su tipo y su pila originales, sin una `TargetInvocationException` que haya que desenvolver. Gracias a eso el manejador HTTP reconoce `ValidationFailedException`.
- **Sin la trampa de la covarianza.** `IRequest<TResponse>` es invariante, y el dispatcher comprueba que el tipo de respuesta pedido coincide con el que declara la petición.
- **Guarda contra comandos anidados.** Si se despacha un comando mientras otro se está ejecutando en el mismo flujo, se lanza `NestedCommandDispatchException` (ver §15).

```csharp
namespace Acme.Shared.Application.Dispatch;

using System.Collections.Concurrent;
using Microsoft.Extensions.DependencyInjection;

/// <summary>In-house mediator behind ISender/IDispatcher (ADR-0005). Scoped: handlers and behaviors are
/// resolved from the caller's scope, so they share its DbContexts, request context and current user.</summary>
public sealed class Dispatcher(IServiceProvider services) : IDispatcher
{
    // One executor per request type, built once. Request type → RequestExecutor<TResponse>.
    private static readonly ConcurrentDictionary<Type, object> Executors = new();

    // Command currently executing in this async flow (nested-command guard, §15).
    private static readonly AsyncLocal<Type?> ExecutingCommand = new();

    public Task SendAsync(ICommand command, CancellationToken cancellationToken = default) =>
        SendAsync<Unit>(command, cancellationToken);

    public Task<TResponse> SendAsync<TResponse>(
        IRequest<TResponse> request,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);

        var executor = (RequestExecutor<TResponse>)Executors.GetOrAdd(
            request.GetType(),
            static (requestType, responseType) => CreateExecutor(requestType, responseType),
            typeof(TResponse));

        return request is IBaseCommand
            ? ExecuteCommandAsync(executor, request, cancellationToken)
            : executor.ExecuteAsync(request, services, cancellationToken);
    }

    private async Task<TResponse> ExecuteCommandAsync<TResponse>(
        RequestExecutor<TResponse> executor,
        IRequest<TResponse> command,
        CancellationToken cancellationToken)
    {
        if (ExecutingCommand.Value is { } outer)
        {
            throw new NestedCommandDispatchException(outer, command.GetType());
        }

        // An AsyncLocal set inside an async method is visible to everything awaited below
        // and is restored for the caller when this method returns.
        ExecutingCommand.Value = command.GetType();
        try
        {
            return await executor.ExecuteAsync(command, services, cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            ExecutingCommand.Value = null;
        }
    }

    private static object CreateExecutor(Type requestType, Type responseType)
    {
        var declared = requestType
            .GetInterfaces()
            .Where(i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IRequest<>))
            .ToArray();

        if (declared.Length != 1)
        {
            throw new InvalidOperationException(
                $"Request '{requestType.FullName}' must implement exactly one IRequest<TResponse>; it implements {declared.Length}.");
        }

        var declaredResponse = declared[0].GetGenericArguments()[0];
        if (declaredResponse != responseType)
        {
            throw new InvalidOperationException(
                $"Request '{requestType.FullName}' declares response '{declaredResponse.FullName}' " +
                $"but was sent expecting '{responseType.FullName}'.");
        }

        var executorType = typeof(RequestExecutor<,>).MakeGenericType(requestType, responseType);
        return Activator.CreateInstance(executorType)!;
    }
}

/// <summary>Typed pipeline runner for one response type; the concrete subclass knows the request type.</summary>
internal abstract class RequestExecutor<TResponse>
{
    public abstract Task<TResponse> ExecuteAsync(
        IRequest<TResponse> request, IServiceProvider services, CancellationToken cancellationToken);
}

internal sealed class RequestExecutor<TRequest, TResponse> : RequestExecutor<TResponse>
    where TRequest : IRequest<TResponse>
{
    public override Task<TResponse> ExecuteAsync(
        IRequest<TResponse> request, IServiceProvider services, CancellationToken cancellationToken)
    {
        var typedRequest = (TRequest)request;

        var handler = services.GetService<IRequestHandler<TRequest, TResponse>>()
            ?? throw new InvalidOperationException(
                $"No handler registered for '{typeof(TRequest).FullName}'. " +
                "Register the module's handlers with services.AddRequestHandlers(assembly).");

        RequestHandlerDelegate<TResponse> pipeline = token => handler.HandleAsync(typedRequest, token);

        // GetServices returns behaviors in registration order. Wrapping from last to first makes the
        // first-registered behavior the outermost one.
        var resolved = services.GetServices<IPipelineBehavior<TRequest, TResponse>>();
        var behaviors = resolved as IPipelineBehavior<TRequest, TResponse>[] ?? resolved.ToArray();

        for (var i = behaviors.Length - 1; i >= 0; i--)
        {
            var behavior = behaviors[i];
            var next = pipeline;
            pipeline = token => behavior.HandleAsync(typedRequest, next, token);
        }

        return pipeline(cancellationToken);
    }
}

/// <summary>Thrown when a command is dispatched while another command is executing in the same flow.
/// Shared logic between commands belongs in an orchestrator (see 07-orchestrators.md).</summary>
public sealed class NestedCommandDispatchException(Type outerCommand, Type innerCommand)
    : InvalidOperationException(
        $"Command '{innerCommand.Name}' was dispatched while '{outerCommand.Name}' is executing. " +
        "Commands must not dispatch other commands: the inner TransactionBehavior would commit the outer " +
        "command's partial changes. Extract the shared logic into an orchestrator.")
{
    public Type OuterCommand { get; } = outerCommand;

    public Type InnerCommand { get; } = innerCommand;
}
```

Notas:

- `RequestExecutor<TResponse>` y `RequestExecutor<TRequest,TResponse>` son dos clases distintas (tienen distinta aridad), y eso es legal en C#.
- La caché usa el `Type` como clave, no el nombre, así que dos peticiones con el mismo nombre en módulos distintos no chocan.
- El dispatcher no prohíbe despachar queries dentro de un comando. Aun así, desde un handler es mejor leer directamente con el repositorio de lectura, porque una query despachada vuelve a pasar por validación y telemetría.
- En un worker se crea un scope por mensaje y `ISender` se resuelve desde ese scope.

---

## 5. Registro por escaneo de ensamblados

Lo normal es que cada módulo registre **sus propios** handlers y validadores desde su extensión `Add{Module}()` (ADR-0005: el registro es responsabilidad de cada módulo). `AddAcmeDispatch` registra el mediador. Si se le pasan ensamblados, también los escanea, lo que es cómodo en soluciones de Nivel 1 con un solo proyecto de aplicación.

```csharp
namespace Acme.Shared.Application.DependencyInjection;

using System.Reflection;
using Acme.Shared.Application.Dispatch;
using Acme.Shared.Application.Validation;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

public static class DispatchServiceCollectionExtensions
{
    /// <summary>Registers the mediator (idempotent) and, optionally, scans the given assemblies.</summary>
    public static IServiceCollection AddAcmeDispatch(this IServiceCollection services, params Assembly[] handlerAssemblies)
    {
        services.TryAddScoped<Dispatcher>();
        services.TryAddScoped<IDispatcher>(sp => sp.GetRequiredService<Dispatcher>());
        services.TryAddScoped<ISender>(sp => sp.GetRequiredService<Dispatcher>());

        foreach (var assembly in handlerAssemblies.Distinct())
        {
            services.AddRequestHandlers(assembly);
        }

        return services;
    }

    /// <summary>Registers every handler and validator in <paramref name="assembly"/>.
    /// Called from each module's Add{Module}() extension.</summary>
    public static IServiceCollection AddRequestHandlers(this IServiceCollection services, Assembly assembly)
    {
        ArgumentNullException.ThrowIfNull(assembly);

        foreach (var type in GetLoadableTypes(assembly))
        {
            if (type is not { IsClass: true, IsAbstract: false, IsGenericTypeDefinition: false })
            {
                continue;
            }

            foreach (var iface in type.GetInterfaces())
            {
                if (!iface.IsGenericType)
                {
                    continue;
                }

                var definition = iface.GetGenericTypeDefinition();
                if (definition == typeof(IRequestHandler<,>))
                {
                    RegisterHandler(services, iface, type);
                }
                else if (definition == typeof(IValidator<>) || definition == typeof(IAsyncValidator<>))
                {
                    services.TryAddEnumerable(ServiceDescriptor.Scoped(iface, type));
                }
            }
        }

        return services;
    }

    private static void RegisterHandler(IServiceCollection services, Type serviceType, Type implementation)
    {
        var existing = services.FirstOrDefault(d => d.ServiceType == serviceType);
        if (existing is not null)
        {
            if (existing.ImplementationType == implementation)
            {
                return; // same assembly scanned twice: harmless
            }

            throw new InvalidOperationException(
                $"Request '{serviceType.GenericTypeArguments[0].FullName}' has more than one handler: " +
                $"'{existing.ImplementationType?.FullName}' and '{implementation.FullName}'.");
        }

        services.AddScoped(serviceType, implementation);
    }

    private static IEnumerable<Type> GetLoadableTypes(Assembly assembly)
    {
        try
        {
            return assembly.GetTypes();
        }
        catch (ReflectionTypeLoadException ex)
        {
            return ex.Types.OfType<Type>();
        }
    }
}
```

Uso en un módulo (el host llama a `RegisterServices` de cada `IModule` de `AcmeModules.All`, ver §7.2):

```csharp
namespace Acme.Modules.Orders.Api;

public sealed class OrdersModule : IModule
{
    public IServiceCollection RegisterServices(IServiceCollection services)
    {
        services.AddRequestHandlers(typeof(OrdersModule).Assembly);
        // persistence, orchestrators... see 05-modulo-de-ejemplo-y-composicion.md
        return services;
    }

    // Name, MapEndpoints: see 01-arquitectura-y-modulos.md and 05-modulo-de-ejemplo-y-composicion.md
}
```

Tiempos de vida: `Dispatcher`, handlers y validadores son **Scoped**; los behaviors son **Transient** porque no guardan estado. Los handlers pueden ser `internal`, porque el escaneo los encuentra igual.

Además, un test de arquitectura (ver `06-testing-y-reglas-de-arquitectura.md`) comprueba que **cada** tipo de petición de cada módulo tiene exactamente un handler. Así el error sale en CI y no en la primera llamada.

---

## 6. Result, Error y ErrorType

Viven en el proyecto `Acme.Shared.Contracts`, que no tiene dependencias de paquetes. Los handlers devuelven `Result` para los fallos de negocio esperados y solo lanzan excepciones ante algo inesperado (ADR-0005). Esta es la definición canónica; `01-arquitectura-y-modulos.md` §11 la reproduce para el mapeo HTTP.

```csharp
namespace Acme.Shared.Contracts.Results;

/// <summary>Lets non-generic code (behaviors) read the value of any Result&lt;T&gt; without reflection.</summary>
public interface IValueResult
{
    /// <summary>The value when successful; null on failure.</summary>
    object? BoxedValue { get; }
}

public class Result
{
    protected Result(bool isSuccess, Error error)
    {
        if (isSuccess && error != Error.None)
        {
            throw new InvalidOperationException("A successful result cannot carry an error.");
        }

        if (!isSuccess && error == Error.None)
        {
            throw new InvalidOperationException("A failed result must carry an error.");
        }

        IsSuccess = isSuccess;
        Error = error;
    }

    public bool IsSuccess { get; }

    public bool IsFailure => !IsSuccess;

    public Error Error { get; }

    public static Result Success() => new(true, Error.None);

    public static Result Failure(Error error) => new(false, error);

    public static Result<TValue> Success<TValue>(TValue value) => new(value, true, Error.None);

    public static Result<TValue> Failure<TValue>(Error error) => new(default, false, error);

    /// <summary>`return OrderErrors.NotEditable(...);` in a method returning Result.</summary>
    public static implicit operator Result(Error error) => Failure(error);
}

/// <summary>A result that carries a value on success. Derives from Result so behaviors can gate on
/// <c>response is Result { IsFailure: true }</c> for any T.</summary>
public sealed class Result<TValue> : Result, IValueResult
{
    private readonly TValue? _value;

    internal Result(TValue? value, bool isSuccess, Error error)
        : base(isSuccess, error) => _value = value;

    public TValue Value => IsSuccess
        ? _value!
        : throw new InvalidOperationException("Cannot access the value of a failed result.");

    object? IValueResult.BoxedValue => IsSuccess ? _value : null;

    public TOut Match<TOut>(Func<TValue, TOut> onSuccess, Func<Error, TOut> onFailure) =>
        IsSuccess ? onSuccess(_value!) : onFailure(Error);

    public Result<TOut> Map<TOut>(Func<TValue, TOut> map) =>
        IsSuccess ? Success(map(_value!)) : Failure<TOut>(Error);

    // `return dto;` and `return OrderErrors.NotFound(id);` both compile in a Result<OrderDto> method.
    // C# ignores user-defined conversions when TValue is an interface type: use Result.Success(...) there.
    public static implicit operator Result<TValue>(TValue value) => Success(value);

    public static implicit operator Result<TValue>(Error error) => Failure<TValue>(error);
}
```

```csharp
namespace Acme.Shared.Contracts.Results;

/// <summary>Typed failure. Member is used only by the validation channel (errors dictionary key).</summary>
public sealed record Error(string Code, string Message, ErrorType Type, string? Member = null)
{
    public static readonly Error None = new(string.Empty, string.Empty, ErrorType.None);

    public static Error Validation(string code, string message, string? member = null) =>
        new(code, message, ErrorType.Validation, member);

    public static Error NotFound(string code, string message) => new(code, message, ErrorType.NotFound);

    public static Error Conflict(string code, string message) => new(code, message, ErrorType.Conflict);

    public static Error Forbidden(string code, string message) => new(code, message, ErrorType.Forbidden);

    public static Error Failure(string code, string message) => new(code, message, ErrorType.Failure);

    public static Error NotImplemented(string code, string message) => new(code, message, ErrorType.NotImplemented);
}

public enum ErrorType
{
    None = 0,
    Validation = 1,
    NotFound = 2,
    Conflict = 3,
    Failure = 4,
    NotImplemented = 5,
    Forbidden = 6,
}
```

**Convención de códigos:** `"<modulo>.<motivo>"` en snake_case (`orders.not_found`, `orders.not_editable`). Cada módulo agrupa sus errores en una clase estática `<Modulo>Errors`:

```csharp
namespace Acme.Modules.Orders.Application;

internal static class OrderErrors
{
    public static Error NotFound(Guid orderId) =>
        Error.NotFound("orders.not_found", $"Order {orderId} does not exist.");

    public static Error NotEditable(Guid orderId, OrderStatus status) =>
        Error.Conflict("orders.not_editable", $"Order {orderId} cannot be edited in status {status}.");
}
```

**Mapeo a HTTP.** La implementación completa (`ResultHttpExtensions`, `ProblemTypes`, `CustomizeProblemDetails` y los manejadores de excepciones) está en `01-arquitectura-y-modulos.md` §11. Resumen:

| Origen | HTTP | ProblemDetails `type` |
|---|---|---|
| `Result.Success()` | 204 | — |
| `Result.Success(value)` | 200 + valor | — |
| `ErrorType.Validation` devuelto o `ValidationFailedException` lanzada | 400 | `validation`, siempre con el diccionario `errors` |
| `ErrorType.NotFound` | 404 | `not-found` |
| `ErrorType.Conflict` | 409 | `conflict` |
| `ErrorType.Forbidden` o `PermissionDeniedException` | 403 | `forbidden` |
| `ErrorType.NotImplemented` | 501 | `not-implemented` |
| `ErrorType.Failure` u otra excepción | 500 | `internal` |
| `OperationSyncResult` con `Status = Rejected*` | 409 / 422 / 403 | ver `04-outbox-e-idempotencia.md` |

Hay **dos canales de fallo**, y es intencionado:

1. **Validación de forma:** el pipeline **lanza** `ValidationFailedException` con todos los fallos agregados. Es un `IExpectedFailure`, así que la telemetría no lo cuenta como error.
2. **Fallo de negocio:** el handler **devuelve** `Result.Failure(...)`. El `TransactionBehavior` lo ve y no guarda.

Los dos canales acaban en el mismo formato RFC 9457 porque los mapea el mismo código compartido. El marcador `IExpectedFailure` está en `Acme.Shared.Contracts.Observability` (ver `01` §12.1).

---

## 7. El pipeline: orden canónico y por qué

Orden de ejecución, de fuera hacia dentro:

```
Observability → Validation → Authorization → Idempotency → Transaction → OutboxEnqueue → Handler
```

| # | Behavior | Actúa sobre | Por qué en esta posición |
|---|---|---|---|
| 1 | `ObservabilityPipelineBehavior` | todo | Es el más externo para que la traza, la duración y la categoría del resultado incluyan también los rechazos de validación e idempotencia (ADR-0006, R-009). |
| 2 | `ValidationPipelineBehavior` | peticiones con validadores | Rechaza la entrada inválida antes de gastar en autorización, idempotencia o base de datos. Así una petición inválida nunca reserva un `OperationId`. |
| 3 | `AuthorizationPipelineBehavior` | peticiones con `[RequiresPermission]` | Va antes de la idempotencia: quien no tiene permiso no debe poder reservar una operación ni leer un resultado guardado (R-017, ADR-0007). |
| 4 | `IdempotencyBehavior` | `IReplayableCommand` | Deduplica y guarda la reserva **antes** de abrir la transacción de negocio, y finaliza **después** de que esa transacción haga commit (R-013, ADR-0012 §5). |
| 5 | `TransactionBehavior` | comandos (`IBaseCommand`) | Hace commit solo si el handler devuelve un `Result` correcto. Los handlers nunca guardan (ADR-0005 §4). |
| 6 | `OutboxEnqueueBehavior` | comandos | Es el más interno: se ejecuta justo al volver el handler, con el `DbContext` aún sin guardar. Así los mensajes del outbox se guardan en el mismo `SaveChanges` que el cambio de negocio (R-012, ADR-0010). |

Qué ocurre según el tipo de petición:

| Petición | Validation | Authorization | Idempotency | Transaction | Outbox | Handler |
|---|---|---|---|---|---|---|
| Query | valida | comprueba si está marcada | no interviene | no interviene (sin commit) | no interviene | se ejecuta |
| Comando normal | valida | comprueba si está marcado | no interviene | commit si no falla | encola si hay intents | se ejecuta |
| Comando reintentable, primera vez | valida | ídem | reserva, deja seguir y finaliza | commit | encola | se ejecuta |
| Comando reintentable, repetido | valida | ídem | devuelve el resultado guardado | no se llega | no se llega | **no** se ejecuta |
| Falla la validación | lanza `ValidationFailedException` | no se llega | no se llega | no se llega | no se llega | **no** se ejecuta → 400 |

### 7.1 El orden se registra en un solo sitio

El orden no depende de en qué orden se llamen los métodos. Cada behavior se asigna a una **etapa** (`PipelineStage`), y `AddAcmePipeline` los registra ordenados por etapa. Se llama **una sola vez**, desde el método de registro del host.

```csharp
namespace Acme.Shared.Application.Dispatch;

using Microsoft.Extensions.DependencyInjection;

/// <summary>Canonical stages. The numeric value fixes the order (lower = outer).</summary>
public enum PipelineStage
{
    Observability = 100,
    Validation = 200,
    Authorization = 300,
    Idempotency = 400,
    Transaction = 500,
    OutboxEnqueue = 600,
}

public sealed class PipelineBuilder
{
    private readonly SortedDictionary<PipelineStage, Type> _stages = new();

    public PipelineBuilder Use(PipelineStage stage, Type openGenericBehavior)
    {
        ArgumentNullException.ThrowIfNull(openGenericBehavior);

        var isBehavior = openGenericBehavior.IsGenericTypeDefinition
            && openGenericBehavior.GetInterfaces().Any(i =>
                i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IPipelineBehavior<,>));
        if (!isBehavior)
        {
            throw new ArgumentException(
                $"'{openGenericBehavior.Name}' must be an open generic implementing IPipelineBehavior<,>.",
                nameof(openGenericBehavior));
        }

        if (!_stages.TryAdd(stage, openGenericBehavior))
        {
            throw new InvalidOperationException(
                $"Pipeline stage '{stage}' is already configured with '{_stages[stage].Name}'.");
        }

        return this;
    }

    internal IEnumerable<Type> OrderedBehaviors => _stages.Values;
}

public static class PipelineServiceCollectionExtensions
{
    public static IServiceCollection AddAcmePipeline(this IServiceCollection services, Action<PipelineBuilder> configure)
    {
        ArgumentNullException.ThrowIfNull(configure);

        if (services.Any(d => d.ServiceType == typeof(IPipelineBehavior<,>)))
        {
            throw new InvalidOperationException(
                "The dispatch pipeline is already configured. Call AddAcmePipeline exactly once, in the host.");
        }

        var builder = new PipelineBuilder();
        configure(builder);

        foreach (var behavior in builder.OrderedBehaviors)
        {
            services.AddTransient(typeof(IPipelineBehavior<,>), behavior);
        }

        return services;
    }
}
```

Atajos en `Acme.Shared.Application.Behaviors`:

```csharp
namespace Acme.Shared.Application.Behaviors;

using Acme.Shared.Application.Dispatch;

public static class PipelineBuilderExtensions
{
    public static PipelineBuilder UseObservability(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.Observability, typeof(ObservabilityPipelineBehavior<,>));

    public static PipelineBuilder UseValidation(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.Validation, typeof(ValidationPipelineBehavior<,>));

    public static PipelineBuilder UseAuthorization(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.Authorization, typeof(AuthorizationPipelineBehavior<,>));

    public static PipelineBuilder UseTransaction(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.Transaction, typeof(TransactionBehavior<,>));

    public static PipelineBuilder UseOutboxEnqueue(this PipelineBuilder pipeline) =>
        pipeline.Use(PipelineStage.OutboxEnqueue, typeof(OutboxEnqueueBehavior<,>));

    // UseIdempotency() is defined in IdempotencyPipelineExtensions, next to IdempotencyBehavior
    // (04-outbox-e-idempotencia.md §8.5): pipeline.Use(PipelineStage.Idempotency, typeof(IdempotencyBehavior<,>))
}
```

### 7.2 El host registra todo desde un método que los tests pueden llamar

Para que el test de orden revise **el registro real** y no una copia, el `Program.cs` de la API delega el registro de servicios en un método público:

```csharp
namespace Acme.Api;

public static class ApiServiceRegistration
{
    public static IServiceCollection AddAcmeApi(
        this IServiceCollection services, IConfiguration configuration, IHostEnvironment environment)
    {
        services.AddAcmeApiVersioning();
        services.AddAcmeRequestContext();
        services.AddAcmeCurrentUser();
        services.AddAcmeAuthentication(configuration, environment);
        services.AddAuthorizationModule();
        services.AddAcmeAuthorizationPolicies(
            AcmeModules.All.OfType<IProvidesAuthorizationPolicies>().SelectMany(m => m.GetPolicies())
                .Concat(AcmePolicies.GeneralPolicies).ToArray());
        services.AddAcmeExceptionHandling();
        services.AddAcmeDispatch();
        services.AddAcmeHealthChecks(configuration);
        services.AddAcmeOpenApi(AcmeModules.All, configuration);

        // Each module registers its own handlers, validators, persistence... (AcmeModules.All, see 01 §13.2)
        foreach (var module in AcmeModules.All)
        {
            module.RegisterServices(services);
        }

        // + host-only concrete wiring (Dapper executors, EF persistence, outbox producer): see 03/04/05

        services.AddAcmePipeline(pipeline => pipeline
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

```csharp
// Program.cs (full version in 05-modulo-de-ejemplo-y-composicion.md)
var builder = WebApplication.CreateBuilder(args);
StartupConfigurationValidator.Validate(builder.Configuration, builder.Environment);
builder.AddServiceDefaults();
builder.AddAcmeObservability();
builder.Services.AddAcmeApi(builder.Configuration, builder.Environment);

var app = builder.Build();
// ... middleware (§11)
foreach (var module in AcmeModules.All) module.MapEndpoints(app);   // same list as registration
```

`AcmeModules.All` (en `Acme.Api`) es la lista única de `IModule`; añadir un módulo es una línea (definida en `01-arquitectura-y-modulos.md` §13.2).

En Nivel 1 se quitan `UseIdempotency()` y `UseOutboxEnqueue()`, y el resto mantiene su orden relativo. El test que lo comprueba está en §17.4.

---

## 8. ObservabilityPipelineBehavior

Es el más externo. Por cada petición abre un span, registra la duración y escribe un log, siempre con la **categoría real del resultado**: un `Result` fallido **no** cuenta como éxito, y la duración se registra también cuando hay una excepción. Usa los puertos `IAppLogger<T>`, `ITracer` e `IMetrics` y las constantes `AcmeTags` definidos en `01-arquitectura-y-modulos.md` §12.1. Ningún proyecto de aplicación referencia directamente `ActivitySource`, `Meter` ni OpenTelemetry. Los mensajes de log son descriptores fijos sin marcadores `{...}`, y todo lo variable va en tags (el `AppLogger` los convierte en atributos estructurados).

| Resultado | `acme.result_category` | Span en error | Contador `acme.dispatch.failures` | Log |
|---|---|---|---|---|
| `Result` correcto o respuesta que no es `Result` | `success` | no | no | Info |
| `Result` fallido de tipo Validation, NotFound, Conflict, Forbidden o NotImplemented | `validation`, `not_found`, ... | no | sí | Info |
| `Result` fallido de tipo `Failure` | `failure` | no | sí | Warn |
| `IExpectedFailure` lanzada | `validation` | no | sí | Info |
| Cualquier otra excepción | `exception` | sí (`RecordException`) | sí | Error |

```csharp
// Acme.Shared.Application.Behaviors/ObservabilityPipelineBehavior.cs
using System.Diagnostics;
using Acme.Shared.Application.Dispatch;
using Acme.Shared.Contracts.Observability;
using Acme.Shared.Contracts.Results;
using Acme.Shared.Contracts.Traceability;

namespace Acme.Shared.Application.Behaviors;

public sealed class ObservabilityPipelineBehavior<TRequest, TResponse>(
    IAppLogger<TRequest> logger,
    ITracer tracer,
    IMetrics metrics,
    IRequestContext requestContext) : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    private static readonly string RequestName = typeof(TRequest).Name;
    private static readonly string ModuleName = ModuleNameOf(typeof(TRequest));

    public async Task<TResponse> HandleAsync(
        TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken cancellationToken)
    {
        var stopwatch = Stopwatch.StartNew();
        using var span = tracer.StartSpan(
            $"{ModuleName}.{RequestName}",
            (AcmeTags.Module, ModuleName),
            (AcmeTags.RequestType, RequestName),
            (AcmeTags.CorrelationId, requestContext.CorrelationId));

        try
        {
            var response = await next(cancellationToken).ConfigureAwait(false);
            Record(Categorize(response), stopwatch.Elapsed, exception: null);
            return response;
        }
        catch (Exception ex) when (ex is IExpectedFailure)
        {
            Record("validation", stopwatch.Elapsed, exception: null);   // expected: never an error signal
            throw;
        }
        catch (Exception ex)
        {
            tracer.RecordException(ex);
            Record("exception", stopwatch.Elapsed, ex);
            throw;   // never swallow
        }
    }

    private void Record(string category, TimeSpan elapsed, Exception? exception)
    {
        tracer.SetTag(AcmeTags.ResultCategory, category);

        (string, object?)[] tags =
        [
            (AcmeTags.Module, ModuleName),
            (AcmeTags.RequestType, RequestName),
            (AcmeTags.ResultCategory, category),
        ];

        metrics.RecordDuration("acme.dispatch.duration", elapsed, tags);

        if (category != "success")
        {
            metrics.Increment("acme.dispatch.failures", tags);
        }

        (string, object?)[] logTags = [.. tags, (AcmeTags.CorrelationId, requestContext.CorrelationId), ("duration_ms", elapsed.TotalMilliseconds)];

        switch (category)
        {
            case "exception":
                logger.Error(exception, "Request failed with an unhandled exception", logTags);
                break;
            case "failure":
                logger.Warn("Request returned a failure result", logTags);
                break;
            case "success":
                logger.Info("Request handled", logTags);
                break;
            default:   // validation, not_found, conflict, forbidden, not_implemented: expected outcomes
                logger.Info("Request returned an expected failure", logTags);
                break;
        }
    }

    private static string Categorize(TResponse response) => response switch
    {
        Result { IsFailure: true } failed => failed.Error.Type switch
        {
            ErrorType.Validation => "validation",
            ErrorType.NotFound => "not_found",
            ErrorType.Conflict => "conflict",
            ErrorType.Forbidden => "forbidden",
            ErrorType.NotImplemented => "not_implemented",
            _ => "failure",
        },
        _ => "success",
    };

    /// <summary>"Acme.Modules.Orders.Application..." → "Orders"; anything else → "Shared".</summary>
    private static string ModuleNameOf(Type type)
    {
        const string marker = ".Modules.";
        var ns = type.Namespace ?? string.Empty;
        var start = ns.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0)
        {
            return "Shared";
        }

        start += marker.Length;
        var end = ns.IndexOf('.', start);
        return end < 0 ? ns[start..] : ns[start..end];
    }
}
```

El nombre del span es `<Modulo>.<Peticion>` (por ejemplo `Orders.PlaceOrderCommand`), y el módulo se deduce del namespace. Solo se puede poner `CorrelationId` en tags y logs: el idioma y el identificador de dispositivo del contexto de petición no (por PII y por cardinalidad).

---

## 9. Validación

**Nivel 1.** Aquí se valida la **forma** de la petición: campos obligatorios, rangos, formatos y duplicados dentro de la propia petición. Las reglas que dependen del estado (¿existe el cliente?, ¿se puede editar el pedido?) van en el handler, en la entidad o en el orchestrator, y devuelven un `Result`.

### 9.1 El puerto

```csharp
namespace Acme.Shared.Application.Validation;

using Acme.Shared.Contracts.Observability;

/// <summary>One validation failure. Member is the request field (camelCase or dotted path), used as key in the
/// RFC 9457 errors dictionary; Code is optional and stable.</summary>
public sealed record ValidationFailure(string Member, string Message, string? Code = null);

/// <summary>Synchronous shape validator (the normal case). Yield nothing when the request is valid.</summary>
public interface IValidator<in TRequest>
{
    IEnumerable<ValidationFailure> Validate(TRequest request);
}

/// <summary>Async variant, only for checks that truly need I/O and are still "shape" (rare).</summary>
public interface IAsyncValidator<in TRequest>
{
    Task<IReadOnlyList<ValidationFailure>> ValidateAsync(TRequest request, CancellationToken cancellationToken);
}

/// <summary>Thrown by the validation behavior with EVERY aggregated failure. Expected failure: mapped to 400,
/// never recorded as error telemetry. Lives in Shared.Application (not in Behaviors) so the HTTP layer can map
/// it without referencing the behavior implementations.</summary>
public sealed class ValidationFailedException : Exception, IExpectedFailure
{
    public ValidationFailedException(string requestType, IReadOnlyList<ValidationFailure> errors)
        : base($"Validation failed for '{requestType}': " +
               string.Join("; ", errors.Select(e => $"{e.Member}: {e.Message}")))
    {
        RequestType = requestType;
        Errors = errors;
    }

    public string RequestType { get; }

    /// <summary>Every aggregated failure; non-empty by construction.</summary>
    public IReadOnlyList<ValidationFailure> Errors { get; }
}
```

### 9.2 El behavior

```csharp
namespace Acme.Shared.Application.Behaviors;

using Acme.Shared.Application.Dispatch;
using Acme.Shared.Application.Validation;

/// <summary>Runs every validator for the request and aggregates ALL failures (no short-circuit on the first
/// validator), so the client sees every invalid field at once. Any failure → the handler never runs.</summary>
public sealed class ValidationPipelineBehavior<TRequest, TResponse>(
    IEnumerable<IValidator<TRequest>> validators,
    IEnumerable<IAsyncValidator<TRequest>> asyncValidators) : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    public async Task<TResponse> HandleAsync(
        TRequest request,
        RequestHandlerDelegate<TResponse> next,
        CancellationToken cancellationToken)
    {
        List<ValidationFailure>? errors = null;

        foreach (var validator in validators)
        {
            foreach (var failure in validator.Validate(request))
            {
                (errors ??= []).Add(failure);
            }
        }

        foreach (var validator in asyncValidators)
        {
            var found = await validator.ValidateAsync(request, cancellationToken).ConfigureAwait(false);
            if (found.Count > 0)
            {
                (errors ??= []).AddRange(found);
            }
        }

        if (errors is { Count: > 0 })
        {
            throw new ValidationFailedException(typeof(TRequest).Name, errors);
        }

        return await next(cancellationToken).ConfigureAwait(false);
    }
}
```

### 9.3 Un validador de ejemplo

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

`new ValidationFailure(member, message)` sin código también es válido; es la forma que usa `07-orchestrators.md`. El miembro se escribe tal como lo envía el cliente en JSON (camelCase). `nameof(...)` produce PascalCase; si se usa, conviene que el manejador HTTP ponga la primera letra en minúscula.

### 9.4 Mapeo a 400

Lo hace `ValidationExceptionHandler`, en `Acme.Shared.Api` (código en `01-arquitectura-y-modulos.md` §11.4). Agrupa `ValidationFailedException.Errors` por `Member` (los fallos sin miembro van a la clave `"$"`) y escribe un `HttpValidationProblemDetails` a través de `IProblemDetailsService`, de modo que el 400 también incluye `traceId` y `correlationId`. Si el cliente necesita los códigos, se añaden como extensión `errorCodes` con las mismas claves.

### 9.5 Opcional: adaptador de FluentValidation

FluentValidation sigue siendo Apache 2.0. Si el equipo lo prefiere, un adaptador lo conecta sin tocar el behavior. Como los dos paquetes definen un `IValidator<T>`, se usa un alias:

```csharp
namespace Acme.Shared.Application.Validation;

using FV = FluentValidation;

/// <summary>Bridges FluentValidation validators into the pipeline's async validator port.</summary>
public sealed class FluentValidationAdapter<TRequest>(IEnumerable<FV.IValidator<TRequest>> inner)
    : IAsyncValidator<TRequest>
{
    public async Task<IReadOnlyList<ValidationFailure>> ValidateAsync(
        TRequest request, CancellationToken cancellationToken)
    {
        var failures = new List<ValidationFailure>();
        foreach (var validator in inner)
        {
            var result = await validator.ValidateAsync(request, cancellationToken).ConfigureAwait(false);
            failures.AddRange(result.Errors.Select(e => new ValidationFailure(
                ToCamelCase(e.PropertyName), e.ErrorMessage, e.ErrorCode)));
        }

        return failures;
    }

    private static string ToCamelCase(string name) =>
        string.IsNullOrEmpty(name) || char.IsLower(name[0]) ? name : char.ToLowerInvariant(name[0]) + name[1..];
}
```

Registro: cada módulo llama a `services.AddValidatorsFromAssembly(moduleAssembly)` (FluentValidation), y el host añade una vez `services.AddScoped(typeof(IAsyncValidator<>), typeof(FluentValidationAdapter<>));`. No mezcles los dos estilos en el mismo módulo.

---

## 10. Autorización

**Decisión (ADR-0007, R-017):** la autorización de negocio se decide en el **borde HTTP**, con políticas con nombre de ASP.NET Core. Es el único punto que se ejecuta en todas las peticiones HTTP, antes de construir el comando, y es donde está la identidad (el token del proveedor OIDC, por ejemplo Entra ID, Auth0 o Keycloak).

El behavior del pipeline **no** repite esa comprobación. Solo actúa sobre las peticiones marcadas con `[RequiresPermission]`, pensadas para caminos que no pasan por HTTP (un worker que despacha en nombre de un usuario, una tarea programada). Si la petición no está marcada, la deja pasar.

**Alternativa descartada:** comprobar los permisos en el pipeline para todas las peticiones. Duplicaría la consulta a base de datos en cada llamada HTTP y obligaría a la capa de aplicación a resolver la identidad, que es responsabilidad del borde.

### 10.1 Contratos (en `Acme.Shared.Contracts.Authorization`)

```csharp
namespace Acme.Shared.Contracts.Authorization;

/// <summary>Data-only description of a named policy: the caller must hold at least one of the codes.</summary>
public sealed record AuthorizationPolicyDescriptor(string PolicyName, IReadOnlyList<string> RequiredPermissionCodes);

/// <summary>Opt-in: a module contributes its own policies without editing a central file (Level 2).</summary>
public interface IProvidesAuthorizationPolicies
{
    IEnumerable<AuthorizationPolicyDescriptor> GetPolicies();
}

/// <summary>Cross-cutting policies available to every module and to the host.</summary>
public static class AcmePolicies
{
    public const string FullControl = "AcmeFullControl";
    public const string FullControlPermissionCode = "app.full_control";

    public static IReadOnlyList<AuthorizationPolicyDescriptor> GeneralPolicies { get; } =
    [
        new(FullControl, [FullControlPermissionCode]),
    ];
}

/// <summary>Implemented by the Authorization module (flat user→role→permission join). Cache per scope.</summary>
public interface IUserPermissionsQuery
{
    Task<bool> HasAnyPermissionAsync(string userId, IReadOnlySet<string> permissionCodes, CancellationToken ct);
}

/// <summary>The identity the OIDC token carries (stable subject first, email as fallback).</summary>
public sealed record ExternalIdentity(string Subject, string? Email);

/// <summary>Maps an external identity to the local user; null when none or ambiguous (never pick one at random).</summary>
public interface IIdentityResolver
{
    Task<CurrentUserData?> ResolveAsync(ExternalIdentity identity, CancellationToken ct);
}

/// <summary>Business context of the caller, available after authentication. No roles/permissions list:
/// permissions are decided by policies, not by inspecting this object.</summary>
public interface ICurrentUser
{
    string UserId { get; }
    string UserName { get; }
    string? Email { get; }
}

public sealed record CurrentUserData(string UserId, string UserName, string? Email) : ICurrentUser;
```

Si el negocio necesita más datos del usuario (almacén por defecto, empresa, idioma), se añaden a `CurrentUserData` y los rellena `IIdentityResolver` en la misma consulta. `UserName` es la fuente del usuario de auditoría (ver `03-persistencia-y-unit-of-work.md`).

### 10.2 Autenticación (en `Acme.Shared.Api.Auth`)

Usa las claves de configuración que comprueba `StartupConfigurationValidator` (`01` §13.3): `Authentication:Authority` y `Authentication:Audience`.

```csharp
namespace Acme.Shared.Api.Auth;

using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

public static class AuthenticationRegistration
{
    public static IServiceCollection AddAcmeAuthentication(
        this IServiceCollection services, IConfiguration configuration, IHostEnvironment environment)
    {
        var devBypass = environment.IsDevelopment() && configuration.GetValue<bool>("Auth:DevBypass:Enabled");
        if (devBypass)
        {
            // Development-only scheme that signs in a fixed test principal (see 05-modulo-de-ejemplo-y-composicion.md).
            services.AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
                .AddScheme<Microsoft.AspNetCore.Authentication.AuthenticationSchemeOptions, DevBypassAuthenticationHandler>(
                    JwtBearerDefaults.AuthenticationScheme, _ => { });
            return services;
        }

        services.AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
            .AddJwtBearer(options =>
            {
                options.Authority = configuration["Authentication:Authority"];
                options.Audience = configuration["Authentication:Audience"];
                // Keep short claim names ("scp", "sub", "oid"); otherwise scope policies 403 every token.
                options.MapInboundClaims = false;
            });

        return services;
    }
}
```

### 10.3 Política aportada por un módulo (Nivel 2)

```csharp
namespace Acme.Modules.Orders.Api;

public sealed class OrdersModule : IModule, IProvidesAuthorizationPolicies
{
    // ASP.NET Core policy names (registered by the host) and the permission codes they require.
    public const string OrdersReadPolicy = "ORDERS_READ";
    public const string OrdersWritePolicy = "ORDERS_WRITE";

    public IEnumerable<AuthorizationPolicyDescriptor> GetPolicies() =>
    [
        new(OrdersReadPolicy, ["orders.read", "orders.write"]),
        new(OrdersWritePolicy, ["orders.write"]),
    ];

    // Name, RegisterServices, MapEndpoints: see 05-modulo-de-ejemplo-y-composicion.md §8.2
}
```

El host las reúne todas:

```csharp
services.AddAcmeAuthorizationPolicies(
    modules.OfType<IProvidesAuthorizationPolicies>()
        .SelectMany(m => m.GetPolicies())
        .Concat(AcmePolicies.GeneralPolicies)
        .ToArray());
```

### 10.4 Registro de políticas y manejador de permisos

```csharp
namespace Acme.Shared.Api.Auth;

using Acme.Shared.Contracts.Authorization;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authorization;
using Microsoft.Extensions.DependencyInjection;

public sealed record PermissionsRequirement(IReadOnlyList<string> PermissionCodes) : IAuthorizationRequirement;

public static class AuthorizationPolicyRegistration
{
    public const string ApiAccessPolicyName = "AcmeApiAccess";

    /// <summary>Scope every token must carry. Adjust to your OIDC provider's API scope.</summary>
    public const string RequiredScope = "api.access";

    /// <summary>Single AddAuthorization call: the authenticated + scope fallback, plus one real policy per descriptor.</summary>
    public static IServiceCollection AddAcmeAuthorizationPolicies(
        this IServiceCollection services, IEnumerable<AuthorizationPolicyDescriptor> descriptors)
    {
        services.AddScoped<IAuthorizationHandler, PermissionsAuthorizationHandler>();

        services.AddAuthorization(options =>
        {
            var apiAccess = new AuthorizationPolicyBuilder(JwtBearerDefaults.AuthenticationScheme)
                .RequireAuthenticatedUser()
                .RequireAssertion(ctx => ctx.User.FindFirst("scp")?.Value
                    .Split(' ', StringSplitOptions.RemoveEmptyEntries)
                    .Contains(RequiredScope, StringComparer.OrdinalIgnoreCase) == true)
                .Build();

            options.AddPolicy(ApiAccessPolicyName, apiAccess);
            options.FallbackPolicy = apiAccess; // every endpoint needs it unless .AllowAnonymous()

            foreach (var descriptor in descriptors)
            {
                options.AddPolicy(descriptor.PolicyName, policy => policy
                    .Combine(apiAccess)
                    .AddRequirements(new PermissionsRequirement(descriptor.RequiredPermissionCodes)));
            }
        });

        return services;
    }
}
```

```csharp
namespace Acme.Shared.Api.Auth;

using System.Security.Claims;
using Acme.Shared.Contracts.Authorization;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging;

/// <summary>The authoritative HTTP permission check. Fails closed: no identity, ambiguous identity or missing
/// permission → no Succeed → 403. The resolved user is cached in HttpContext.Items for CurrentUserContextMiddleware.</summary>
public sealed partial class PermissionsAuthorizationHandler(
    IIdentityResolver identityResolver,
    IUserPermissionsQuery permissions,
    ILogger<PermissionsAuthorizationHandler> logger) : AuthorizationHandler<PermissionsRequirement>
{
    protected override async Task HandleRequirementAsync(
        AuthorizationHandlerContext context, PermissionsRequirement requirement)
    {
        // With endpoint routing the resource is the HttpContext.
        if (context.Resource is not HttpContext httpContext)
        {
            return;
        }

        var user = await CurrentUserResolution.ResolveAsync(httpContext, identityResolver).ConfigureAwait(false);
        if (user is null)
        {
            LogNoIdentity(logger);
            return;
        }

        var allowed = await permissions.HasAnyPermissionAsync(
            user.UserId, requirement.PermissionCodes.ToHashSet(StringComparer.Ordinal), httpContext.RequestAborted)
            .ConfigureAwait(false);
        if (!allowed)
        {
            LogMissingPermission(logger, user.UserId);
            return;
        }

        context.Succeed(requirement);
    }

    [LoggerMessage(Level = LogLevel.Warning, Message = "Permission check denied: no unambiguous local user for the caller.")]
    private static partial void LogNoIdentity(ILogger logger);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Permission check denied: user {UserId} holds none of the required permissions.")]
    private static partial void LogMissingPermission(ILogger logger, string userId);
}

/// <summary>Resolves (once per request) the local user behind the token and caches it in HttpContext.Items.</summary>
internal static class CurrentUserResolution
{
    private const string ItemsKey = "Acme.Auth.ResolvedUser";

    public static async Task<CurrentUserData?> ResolveAsync(HttpContext httpContext, IIdentityResolver resolver)
    {
        if (httpContext.Items.TryGetValue(ItemsKey, out var cached))
        {
            return cached as CurrentUserData;
        }

        var identity = FromPrincipal(httpContext.User);
        var user = identity is null
            ? null
            : await resolver.ResolveAsync(identity, httpContext.RequestAborted).ConfigureAwait(false);

        httpContext.Items[ItemsKey] = user;
        return user;
    }

    // Relies on MapInboundClaims = false (10.2) so short claim names survive.
    private static ExternalIdentity? FromPrincipal(ClaimsPrincipal principal)
    {
        var subject = principal.FindFirst("oid")?.Value ?? principal.FindFirst("sub")?.Value;
        if (string.IsNullOrWhiteSpace(subject))
        {
            return null;
        }

        var email = principal.FindFirst("email")?.Value ?? principal.FindFirst("preferred_username")?.Value;
        return new ExternalIdentity(subject, email);
    }
}
```

Este código usa `ILogger` con `[LoggerMessage]` porque vive en `Acme.Shared.Api`, que es infraestructura HTTP. Los endpoints declaran la política con `.RequireAuthorization(OrdersModule.OrdersWritePolicy)`. Un nombre de política no registrado lanza una excepción en tiempo de ejecución, así que el test de políticas (ver `06-testing-y-reglas-de-arquitectura.md`) recorre los endpoints y comprueba que todas existen.

### 10.5 El behavior de autorización

```csharp
namespace Acme.Shared.Application.Authorization;

using Acme.Shared.Contracts.Observability;

/// <summary>Declares the permission codes a request needs when it is dispatched outside HTTP
/// (worker, scheduled job). HTTP endpoints are guarded by named policies instead.</summary>
[AttributeUsage(AttributeTargets.Class, Inherited = false)]
public sealed class RequiresPermissionAttribute(params string[] permissionCodes) : Attribute
{
    public IReadOnlyList<string> PermissionCodes { get; } = permissionCodes;
}

/// <summary>Expected failure: mapped to 403, never recorded as error telemetry.</summary>
public sealed class PermissionDeniedException(string requestType, string reason)
    : Exception($"Permission denied for '{requestType}': {reason}"), IExpectedFailure
{
    public string RequestType { get; } = requestType;
}
```

```csharp
namespace Acme.Shared.Application.Behaviors;

using System.Reflection;
using Acme.Shared.Application.Authorization;
using Acme.Shared.Application.Context;
using Acme.Shared.Application.Dispatch;
using Acme.Shared.Contracts.Authorization;
using Microsoft.Extensions.DependencyInjection;

/// <summary>Pass-through unless the request type carries [RequiresPermission] (R-017). Collaborators are
/// resolved lazily so a Level 1 host without an Authorization module still resolves the behavior.</summary>
public sealed class AuthorizationPipelineBehavior<TRequest, TResponse>(IServiceProvider services)
    : IPipelineBehavior<TRequest, TResponse>
    where TRequest : IRequest<TResponse>
{
    // Read once per closed generic type.
    private static readonly RequiresPermissionAttribute? Requirement =
        typeof(TRequest).GetCustomAttribute<RequiresPermissionAttribute>();

    public async Task<TResponse> HandleAsync(
        TRequest request,
        RequestHandlerDelegate<TResponse> next,
        CancellationToken cancellationToken)
    {
        if (Requirement is null)
        {
            return await next(cancellationToken).ConfigureAwait(false);
        }

        var user = services.GetRequiredService<ICurrentUserAccessor>().Current
            ?? throw new PermissionDeniedException(typeof(TRequest).Name, "no user is associated with this dispatch");

        var allowed = await services.GetRequiredService<IUserPermissionsQuery>()
            .HasAnyPermissionAsync(user.UserId, Requirement.PermissionCodes.ToHashSet(StringComparer.Ordinal), cancellationToken)
            .ConfigureAwait(false);

        if (!allowed)
        {
            throw new PermissionDeniedException(typeof(TRequest).Name, $"user {user.UserId} lacks the required permission");
        }

        return await next(cancellationToken).ConfigureAwait(false);
    }
}
```

`Acme.Shared.Api` mapea `PermissionDeniedException` a 403 con `PermissionDeniedExceptionHandler` (`type = ProblemTypes.Forbidden`), registrado por `AddAcmeExceptionHandling` antes del manejador de 500 (código en `01-arquitectura-y-modulos.md` §11.4).

---

## 11. Contexto de petición y usuario actual

La capa de aplicación necesita dos datos por petición, y debe obtenerlos **sin** depender de `HttpContext`:

- `IRequestContext`: correlación, idioma y dispositivo. Se rellena en **todas** las peticiones, incluidas las anónimas, las rechazadas con 401 o 403 y las de health.
- `ICurrentUser`: el usuario de negocio. Solo existe cuando hay un usuario autenticado y resuelto.

Los dos siguen el mismo patrón. Hay una única instancia Scoped y mutable, que se expone con una interfaz de solo lectura para todo el mundo y con otra de escritura para quien la rellena: un middleware en la API y el propio worker en el WorkerHost. Las implementaciones viven en `Acme.Shared.Application`, sin dependencias de HTTP, para que también sirvan en el worker.

```csharp
namespace Acme.Shared.Contracts.Traceability;

/// <summary>Per-request traceability data. Only CorrelationId is telemetry-safe; Language and DeviceId must
/// never go into tags or log scopes. It carries no OperationId (that is on IReplayableCommand) and no user.</summary>
public interface IRequestContext
{
    string CorrelationId { get; }
    string? Language { get; }
    string? DeviceId { get; }
}
```

```csharp
namespace Acme.Shared.Application.Context;

using Acme.Shared.Contracts.Authorization;
using Acme.Shared.Contracts.Traceability;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

public interface IRequestContextInitializer
{
    /// <summary>Populates the context once; later calls are no-ops.</summary>
    void TryInitialize(string correlationId, string? language, string? deviceId);
}

public sealed class RequestContext : IRequestContext, IRequestContextInitializer
{
    private bool _initialized;
    private string _correlationId = string.Empty;

    // Never empty: code running in a scope nobody initialized still gets a usable id.
    public string CorrelationId
    {
        get
        {
            if (!_initialized)
            {
                TryInitialize(Guid.NewGuid().ToString("N"), language: null, deviceId: null);
            }

            return _correlationId;
        }
    }

    public string? Language { get; private set; }

    public string? DeviceId { get; private set; }

    public void TryInitialize(string correlationId, string? language, string? deviceId)
    {
        if (_initialized)
        {
            return;
        }

        _correlationId = correlationId;
        Language = language;
        DeviceId = deviceId;
        _initialized = true;
    }
}

public interface ICurrentUserAccessor
{
    /// <summary>The caller, or null when nobody is authenticated in this scope.</summary>
    ICurrentUser? Current { get; }
}

public interface ICurrentUserInitializer
{
    void Set(ICurrentUser user);
}

public sealed class CurrentUserAccessor : ICurrentUserAccessor, ICurrentUserInitializer
{
    public ICurrentUser? Current { get; private set; }

    public void Set(ICurrentUser user) => Current ??= user;
}

public static class ContextServiceCollectionExtensions
{
    public static IServiceCollection AddAcmeRequestContext(this IServiceCollection services)
    {
        services.TryAddScoped<RequestContext>();
        services.TryAddScoped<IRequestContext>(sp => sp.GetRequiredService<RequestContext>());
        services.TryAddScoped<IRequestContextInitializer>(sp => sp.GetRequiredService<RequestContext>());
        return services;
    }

    public static IServiceCollection AddAcmeCurrentUser(this IServiceCollection services)
    {
        services.TryAddScoped<CurrentUserAccessor>();
        services.TryAddScoped<ICurrentUserAccessor>(sp => sp.GetRequiredService<CurrentUserAccessor>());
        services.TryAddScoped<ICurrentUserInitializer>(sp => sp.GetRequiredService<CurrentUserAccessor>());

        // Injecting ICurrentUser means "this code requires a user": fail loudly instead of returning an empty user.
        services.TryAddScoped<ICurrentUser>(sp => sp.GetRequiredService<ICurrentUserAccessor>().Current
            ?? throw new InvalidOperationException(
                "ICurrentUser was requested but no authenticated user is associated with this scope. " +
                "Inject ICurrentUserAccessor when the user is optional."));
        return services;
    }
}
```

Middlewares en `Acme.Shared.Api`. La correlación la resuelve antes `CorrelationIdMiddleware` (`01` §12.3), que deja el valor en `HttpContext.Items`. Este middleware **reutiliza** ese valor en lugar de volver a leer la cabecera, así que los dos no pueden dar ids distintos.

```csharp
namespace Acme.Shared.Api.Context;

using Acme.Shared.Api.Auth;
using Acme.Shared.Application.Context;
using Acme.Shared.Contracts.Authorization;
using Acme.Shared.Contracts.Traceability;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

/// <summary>Populates IRequestContext for every request, reusing the id CorrelationIdMiddleware stored.</summary>
internal sealed class RequestContextMiddleware(RequestDelegate next)
{
    public const string DeviceHeader = "X-Device-Id";

    public Task InvokeAsync(HttpContext context, IRequestContextInitializer initializer)
    {
        var correlationId = context.Items[CorrelationId.HeaderName] as string ?? CorrelationId.New().Value;
        var device = context.Request.Headers[DeviceHeader].ToString();

        initializer.TryInitialize(
            correlationId,
            FirstLanguageTag(context.Request.Headers.AcceptLanguage.ToString()),
            device.Length is > 0 and <= 128 ? device : null);

        return next(context);
    }

    // "es-ES, en;q=0.9" → "es-ES". No q-value negotiation.
    private static string? FirstLanguageTag(string header)
    {
        if (string.IsNullOrWhiteSpace(header))
        {
            return null;
        }

        var first = header.Split(',', StringSplitOptions.TrimEntries)[0].Split(';', StringSplitOptions.TrimEntries)[0];
        return first.Length > 0 ? first : null;
    }
}

/// <summary>Runs right after UseAuthorization. Reuses the user resolved by the permission check, or resolves it
/// for authenticated endpoints that only require the fallback policy.</summary>
internal sealed class CurrentUserContextMiddleware(RequestDelegate next)
{
    public async Task InvokeAsync(HttpContext context, IIdentityResolver resolver, ICurrentUserInitializer initializer)
    {
        if (context.User.Identity?.IsAuthenticated == true)
        {
            var user = await CurrentUserResolution.ResolveAsync(context, resolver).ConfigureAwait(false);
            if (user is not null)
            {
                initializer.Set(user);
            }
        }

        await next(context).ConfigureAwait(false);
    }
}

public static class ContextApplicationBuilderExtensions
{
    /// <summary>After UseAcmeCorrelation (reuses its value).</summary>
    public static IApplicationBuilder UseAcmeRequestContext(this IApplicationBuilder app) =>
        app.UseMiddleware<RequestContextMiddleware>();

    /// <summary>UseAuthentication → UseAuthorization → CurrentUserContextMiddleware.</summary>
    public static IApplicationBuilder UseAcmeAuthentication(this IApplicationBuilder app)
    {
        app.UseAuthentication();
        app.UseAuthorization();
        app.UseMiddleware<CurrentUserContextMiddleware>();
        return app;
    }
}
```

Orden en `Program.cs` (coincide con `01` §13.2):

```csharp
app.UseAcmeExceptionHandling();   // outermost: maps pipeline exceptions (400/403/500)
app.UseAcmeCorrelation();         // X-Correlation-Id resolved, echoed, stored in Items
app.UseAcmeRequestContext();      // every request, even anonymous / rejected
app.UseAcmeAuthentication();      // authn → authz → current user
```

En el WorkerHost, para cada mensaje: se crea un scope, se llama a `IRequestContextInitializer.TryInitialize(message.CorrelationId, null, null)`, se llama a `ICurrentUserInitializer.Set(...)` si el mensaje actúa en nombre de un usuario, y después se resuelve el `IOutboxMessageHandler<TMessage>` del mensaje, que devuelve un `OutboxHandlingResult` (`Done`, `Retry`, `Unknown` o `Park`). El worker no pasa por el pipeline (ver `04-outbox-e-idempotencia.md` §6).

---

## 12. IdempotencyBehavior (enchufe)

**Nivel 3.** El código completo (reserva, hash de la petición, replay y recuperación de reservas caducadas) está en `04-outbox-e-idempotencia.md`. Lo que afecta al pipeline es esto:

- Solo actúa si `request is IReplayableCommand`. Las queries y los comandos normales pasan sin coste.
- Como `IReplayableCommand : ICommand<Result<OperationSyncResult>>`, el tipo de respuesta está garantizado en compilación y el behavior puede convertir con `(TResponse)(object)result`.
- **Antes de `next`**, busca la clave `(OperationId, tipo de comando)`:
  - Si ya está finalizada, devuelve el resultado guardado **sin** llamar a `next`: no hay transacción, ni outbox, ni handler.
  - Si está en curso, devuelve `Result.Failure(Error.Conflict("idempotency.in_progress", ...))`, que se convierte en un 409.
  - Si es nueva, guarda una reserva `InProgress` con **su propio** `SaveChanges`. Lo hace en el contexto de idempotencia, que no participa en el `IUnitOfWorkCoordinator` de negocio.
- **Después de `next`**, si el `Result` es correcto, finaliza el registro (la marca de procesado se guarda junto con el cambio de negocio, ver `04` §8). Si falla o lanza, no lo finaliza y la reserva queda recuperable.
- La clave usa el nombre **completo** del tipo de comando (`typeof(TRequest).FullName`), para que dos módulos con un comando del mismo nombre no choquen.

Para activarlo: `UseIdempotency()` en el `PipelineBuilder` y, en el host, `services.AddIdempotency()` (contexto de idempotencia, registrado con `AddWritableDbContext<IdempotencyDbContext>()` de `03`, y almacén), más `IdempotencyOptions`, `IReplayRecoveryDecider` e `IReplayAuthorizationGuard` (registro completo en `04` §10).

---

## 13. TransactionBehavior

**Nivel 1.** Es el **único** sitio donde se guardan los cambios de un comando (ADR-0005 §4, IMP-003). No sabe nada de EF: delega en `IUnitOfWorkCoordinator`, que conoce todas las unidades de trabajo escribibles del scope. La interfaz y su implementación EF (`EfUnitOfWorkCoordinator`) están en `03-persistencia-y-unit-of-work.md` §3.3 y §6. Este es el código canónico, y `03` lo copia tal cual.

Pasos, en este orden:

1. **Query:** pasa sin más. Si deja cambios en el change tracker, se avisa en el log y se descartan, porque solo los comandos cambian estado (R-006).
2. **Comando:** se llama a `BeginCommand`, que falla si ya hay un comando en curso en el mismo scope, porque un handler no puede despachar otro comando (§15).
3. **El handler lanza una excepción:** `DiscardAll()` y se relanza. No se guarda nada.
4. **El handler devuelve un `Result` fallido:** `DiscardAll()` y se devuelve ese `Result`, sin excepción y sin commit. Al limpiar el change tracker, ningún código que se ejecute después en el mismo scope puede guardar esos cambios por accidente.
5. **El handler devuelve éxito:** `CommitAsync()`, que guarda **solo** los contextos que tienen cambios:
   - Si no hay ninguno, no hace nada.
   - Si hay uno, hace un `SaveChangesAsync`, que es atómico e incluye las filas de outbox encoladas en ese contexto.
   - Si hay más de uno, lanza un error. Un comando escribe en el contexto de su módulo (R-002: un escritor por tabla), y dos `SaveChanges` seguidos no son atómicos. La única excepción documentada son los contextos que comparten conexión, que se guardan en una transacción compartida (`PersistenceOptions.AllowSharedTransaction`, ver `03` §6 y §10).

```csharp
namespace Acme.Shared.Application.Behaviors;

using Acme.Shared.Application.Dispatch;
using Acme.Shared.Contracts.Results;
using Acme.Shared.Persistence;
using Microsoft.Extensions.Logging;

/// <summary>Commits a command's changes only after a successful Result (ADR-0005 §4). Handlers never save.</summary>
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

Contrato que usa, copiado de `03` §3.3:

```csharp
namespace Acme.Shared.Persistence;

public interface IUnitOfWorkCoordinator
{
    /// <summary>Marks the start of a command. Throws if a command is already running in this scope.</summary>
    IDisposable BeginCommand(string commandName);

    bool HasPendingChanges { get; }

    /// <summary>Saves the contexts that have changes. More than one dirty writable context is an error
    /// unless they share a connection (then a single shared transaction is used).</summary>
    Task<int> CommitAsync(CancellationToken ct = default);

    /// <summary>Discards tracked changes in every writable context (failed Result or exception).</summary>
    void DiscardAll();
}
```

Notas:

- **Dos guardas contra comandos anidados.** El dispatcher (§4) detecta el comando anidado en el mismo flujo asíncrono antes de entrar en el pipeline, incluso en un host sin persistencia. `BeginCommand` lo detecta por scope. Las dos apuntan al mismo remedio: un orchestrator.
- **Respuestas que no son `Result`.** Si el `TResponse` de un comando no es un `Result` (por ejemplo `Unit`), se considera éxito cuando vuelve sin excepción. Por convención los comandos devuelven `Result` o `Result<T>`, y un test de arquitectura lo comprueba (`06-testing-y-reglas-de-arquitectura.md`).
- **Errores al guardar.** Si falla el guardado (por ejemplo, `DbUpdateConcurrencyException`), la excepción se propaga y la trata el manejador global, que responde 500. Si el comando espera ese caso, el handler debe comprobarlo antes y devolver `Error.Conflict`.
- **Contexto de idempotencia.** Su reserva se confirma por separado a propósito, por eso no está entre las unidades de trabajo del coordinador (`04`).
- **Workers.** No pasan por el pipeline. Llaman a `IUnitOfWork.SaveChangesAsync()` del contexto que necesitan, resuelto por clave (ver `03` §6 y `07-orchestrators.md` §9).

---

## 14. OutboxEnqueueBehavior: intents como datos

**Nivel 3.** El código completo del behavior, del registro de productores y de los contratos está en `04-outbox-e-idempotencia.md` §5.3. Lo que importa para el pipeline es esto:

- El handler **no** llama al escritor del outbox. Su valor de éxito implementa `IHasOutboxIntents` y devuelve la lista de `OutboxIntent` que hay que encolar. Las dos piezas viven en `Acme.Shared.Contracts.Outbox`, sin dependencias.
- `OperationSyncResult`, la respuesta de los comandos reintentables, también implementa `IHasOutboxIntents`, y sus intents llevan `[JsonIgnore]` para que no se serialicen al cliente. Así comandos normales y reintentables siguen **un solo camino** y ningún handler necesita el productor.
- `OutboxEnqueueBehavior` es el **más interno**. Se ejecuta justo al volver el handler y:
  - si es una query, la deja pasar;
  - si el `Result` es fallido, no encola nada;
  - si es un éxito, lee el valor sin reflexión por llamada, encola cada intent en el escritor del contexto del módulo y, si el comando es reintentable, registra la marca de procesado.
- **Nunca guarda.** El `TransactionBehavior`, que está fuera, guarda el cambio de negocio y los mensajes en el mismo `SaveChangesAsync`. Como el mensaje se añade al mismo contexto que ya tiene los cambios del handler, se sigue cumpliendo la regla de un único contexto con cambios.
- Cuando la idempotencia devuelve una respuesta guardada, corta la cadena antes de llegar aquí, así que un replay nunca vuelve a encolar.

Ejemplo con un comando normal del módulo `Orders`:

```csharp
public sealed record OrderConfirmed(Guid OrderId, string Number) : IHasOutboxIntents
{
    [JsonIgnore]
    public IReadOnlyList<OutboxIntent> OutboxIntents { get; init; } = [];
}

// In the handler: declare the effect as data; never touch IOutboxWriter. PostOrderToErp : IOutboxMessage (04 §4).
return Result.Success(new OrderConfirmed(order.Id, order.Number)
{
    OutboxIntents =
    [
        OutboxIntent.Create(new PostOrderToErp(order.Id), operationId: order.Id.ToString(),
                            aggregateType: nameof(Order), aggregateId: order.Id.ToString()),
    ],
});
```

El ejemplo completo de un comando reintentable (`ArchiveDocumentCommand` del módulo `DocumentArchive`, que sube documentos al gestor documental externo) está en `04` §10.

---

## 15. Un comando nunca despacha otro comando

Si un handler despacha otro comando, el `TransactionBehavior` del comando interior guarda **todo** lo que hay en el change tracker del scope, incluidos los cambios a medias del comando exterior. Si después el exterior falla, esos cambios ya están guardados. Además, la validación, la autorización, la idempotencia y la telemetría se ejecutan dos veces para una sola operación de negocio.

Reglas:

- Ni los handlers, ni los orchestrators, ni los servicios de dominio dependen de `ISender` ni de `IDispatcher`. Lo comprueba un test de arquitectura (ver `07-orchestrators.md` §12 y `06-testing-y-reglas-de-arquitectura.md`).
- El dispatcher también lo comprueba en tiempo de ejecución: si se despacha un comando mientras otro se ejecuta en el mismo flujo asíncrono, lanza `NestedCommandDispatchException` (§4).
- La lógica que comparten varios comandos va a un **orchestrator** del módulo. Los handlers lo llaman directamente, dentro de una sola pasada por el pipeline (ver `07-orchestrators.md`).
- Si dos pasos deben guardarse por separado (primero A y luego B, aunque B falle), no es un comando sino un flujo. Hay dos opciones: que el endpoint o el worker despache A y después B (dos operaciones con dos commits), o que A encole en el outbox un mensaje que dispare B (Nivel 3).

---

## 16. Uso desde un endpoint

El endpoint solo hace tres cosas: convertir el cuerpo en un comando, despacharlo y mapear el `Result` (R-006, R-007).

```csharp
namespace Acme.Modules.Orders.Api;

internal static class OrdersEndpoints
{
    public static void Map(RouteGroupBuilder group)
    {
        group.MapGet("/{orderId:guid}", async (Guid orderId, ISender sender, CancellationToken ct) =>
                (await sender.SendAsync(new GetOrderByIdQuery(orderId), ct)).ToHttpResult())
            .WithName("GetOrderById")
            .ProducesResult<OrderDto>()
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
    }
}
```

```csharp
namespace Acme.Modules.Orders.Application.Commands.PlaceOrder;

public sealed record PlaceOrderLine(string Sku, int Quantity, decimal UnitPrice);

public sealed record PlaceOrderCommand(
    string CustomerId,
    string ShippingAddress,
    IReadOnlyList<PlaceOrderLine> Lines) : ICommand<Result<Guid>>;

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

```csharp
namespace Acme.Modules.Orders.Application.Queries.GetOrderById;

public sealed record GetOrderByIdQuery(Guid OrderId) : IQuery<Result<OrderDto>>;

internal sealed class GetOrderByIdHandler(IReadRepository<Order> orders)
    : IQueryHandler<GetOrderByIdQuery, Result<OrderDto>>
{
    public async Task<Result<OrderDto>> HandleAsync(GetOrderByIdQuery query, CancellationToken ct)
    {
        // OrderByIdSpec projects to OrderDto(Id, Number, Status) in SQL (05 §6.1).
        var dto = await orders.SingleOrDefaultAsync(new OrderByIdSpec(query.OrderId), ct);
        return dto is null ? OrderErrors.NotFound(query.OrderId) : dto;
    }
}
```

`Order` (con `Order.Create(externalReference, customerId, shippingAddress)`, `AddLine(sku, quantity, unitPrice)`, `Number` y los estados `Draft`/`Pending`/`Confirmed`/`Cancelled`), `PlaceOrderRequest`, `OrderDto` y `OrderByIdSpec` están en `05-modulo-de-ejemplo-y-composicion.md`.

Carpetas por slice: `Application/Commands/<Nombre>/{<Nombre>Command, <Nombre>Handler, <Nombre>Validator}.cs` y `Application/Queries/<Nombre>/{<Nombre>Query, <Nombre>Handler, <Intencion>Spec, <Dto>}.cs`. Las specifications llevan un nombre que dice su intención (`OrderByIdSpec`, `OrderByExternalReferenceForUpdateSpec`; no `GetByIdSpec`); ver `03-persistencia-y-unit-of-work.md`. `ToHttpResult()` y `ProducesResult<T>()` están en `01-arquitectura-y-modulos.md` §11. El módulo completo está en `05-modulo-de-ejemplo-y-composicion.md`.

---

## 17. Tests

Se usan xUnit, AwesomeAssertions y dobles escritos a mano. Los behaviors se prueban **construyéndolos directamente** y pasando como `next` una lambda. El dispatcher se prueba con un `ServiceCollection` real.

### 17.1 Dobles

```csharp
namespace Acme.Shared.Application.Tests;

public sealed record PingQuery(string Echo) : IQuery<string>;

public sealed class PingQueryHandler : IQueryHandler<PingQuery, string>
{
    public Task<string> HandleAsync(PingQuery request, CancellationToken ct) => Task.FromResult($"pong:{request.Echo}");
}

public sealed record CreateThingCommand(string? Name) : ICommand<Result>;

public sealed class HandlerCalls
{
    public int Count { get; set; }
}

public sealed class CreateThingHandler(HandlerCalls calls) : ICommandHandler<CreateThingCommand, Result>
{
    public Task<Result> HandleAsync(CreateThingCommand request, CancellationToken ct)
    {
        calls.Count++;
        return Task.FromResult(Result.Success());
    }
}

public sealed class CreateThingValidator : IValidator<CreateThingCommand>
{
    public IEnumerable<ValidationFailure> Validate(CreateThingCommand request)
    {
        if (string.IsNullOrWhiteSpace(request.Name))
            yield return new("name", "Name is required.");
    }
}

public sealed record InnerCommand : ICommand;

public sealed class InnerCommandHandler : ICommandHandler<InnerCommand>
{
    public Task<Unit> HandleAsync(InnerCommand request, CancellationToken ct) => Task.FromResult(Unit.Value);
}

// Deliberately wrong: a handler that dispatches another command.
public sealed record OuterCommand : ICommand;

public sealed class OuterCommandHandler(ISender sender) : ICommandHandler<OuterCommand>
{
    public async Task<Unit> HandleAsync(OuterCommand request, CancellationToken ct)
    {
        await sender.SendAsync(new InnerCommand(), ct);
        return Unit.Value;
    }
}

// TransactionBehavior depends on IUnitOfWorkCoordinator (03 §3.3), so this is its double.
// The IUnitOfWork double (SaveChangesAsync, HasPendingChanges, DiscardChanges) is FakeUnitOfWork in 06 §3.2.
public sealed class FakeUnitOfWorkCoordinator : IUnitOfWorkCoordinator
{
    private string? _current;

    public bool Dirty { get; set; }
    public int CommitCount { get; private set; }
    public int DiscardCount { get; private set; }

    public bool HasPendingChanges => Dirty;

    public IDisposable BeginCommand(string commandName)
    {
        if (_current is not null)
            throw new InvalidOperationException($"'{commandName}' dispatched while '{_current}' is running.");
        _current = commandName;
        return new Scope(this);
    }

    public Task<int> CommitAsync(CancellationToken ct = default)
    {
        CommitCount++;
        Dirty = false;
        return Task.FromResult(1);
    }

    public void DiscardAll()
    {
        DiscardCount++;
        Dirty = false;
    }

    private sealed class Scope(FakeUnitOfWorkCoordinator owner) : IDisposable
    {
        public void Dispose() => owner._current = null;
    }
}

public sealed class FixedRequestContext : IRequestContext
{
    public string CorrelationId => "test-correlation";
    public string? Language => null;
    public string? DeviceId => null;
}

public sealed class NoOpAppLogger<T> : IAppLogger<T>
{
    public void Info(string message, params (string Key, object? Value)[] tags) { }
    public void Warn(string message, params (string Key, object? Value)[] tags) { }
    public void Error(Exception? exception, string message, params (string Key, object? Value)[] tags) { }
}

public sealed class RecordingTracer : ITracer
{
    public List<(string Key, object? Value)> Tags { get; } = [];
    public List<Exception> Exceptions { get; } = [];

    public ObservabilityScope StartSpan(string name, params (string Key, object? Value)[] tags) => default;
    public void SetTag(string key, object? value) => Tags.Add((key, value));
    public void RecordException(Exception exception) => Exceptions.Add(exception);
}

public sealed class RecordingMetrics : IMetrics
{
    public List<string> Increments { get; } = [];
    public List<(string Name, (string Key, object? Value)[] Tags)> Durations { get; } = [];

    public void Increment(string name, params (string Key, object? Value)[] tags) => Increments.Add(name);
    public void RecordDuration(string name, TimeSpan elapsed, params (string Key, object? Value)[] tags) =>
        Durations.Add((name, tags));
}

public sealed class BehaviorA<TRequest, TResponse>(List<string> log)
    : IPipelineBehavior<TRequest, TResponse> where TRequest : IRequest<TResponse>
{
    public async Task<TResponse> HandleAsync(TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        log.Add("A:before");
        var response = await next(ct);
        log.Add("A:after");
        return response;
    }
}

public sealed class BehaviorB<TRequest, TResponse>(List<string> log)
    : IPipelineBehavior<TRequest, TResponse> where TRequest : IRequest<TResponse>
{
    public async Task<TResponse> HandleAsync(TRequest request, RequestHandlerDelegate<TResponse> next, CancellationToken ct)
    {
        log.Add("B:before");
        var response = await next(ct);
        log.Add("B:after");
        return response;
    }
}
```

Cuidado: los tests del dispatcher escanean su propio ensamblado de tests, así que se registran **todos** sus handlers y validadores, y todos tienen que poder construirse por DI.

### 17.2 Dispatcher

```csharp
namespace Acme.Shared.Application.Tests;

public sealed class DispatcherTests
{
    private static ServiceProvider BuildProvider(Action<IServiceCollection>? extra = null)
    {
        var services = new ServiceCollection();
        services.AddSingleton<HandlerCalls>();
        services.AddSingleton(typeof(IAppLogger<>), typeof(NoOpAppLogger<>));
        services.AddSingleton<ITracer, RecordingTracer>();
        services.AddSingleton<IMetrics, RecordingMetrics>();
        services.AddScoped<IRequestContext, FixedRequestContext>();
        services.AddAcmeDispatch(typeof(DispatcherTests).Assembly);
        extra?.Invoke(services);
        return services.BuildServiceProvider(new ServiceProviderOptions { ValidateScopes = true });
    }

    [Fact]
    public async Task Resolves_the_handler_and_returns_its_response()
    {
        using var provider = BuildProvider();
        using var scope = provider.CreateScope();

        var result = await scope.ServiceProvider.GetRequiredService<ISender>().SendAsync(new PingQuery("x"));

        result.Should().Be("pong:x");
    }

    [Fact]
    public async Task Behaviors_run_outer_to_inner_in_registration_order()
    {
        var log = new List<string>();
        using var provider = BuildProvider(s =>
        {
            s.AddSingleton(log);
            s.AddTransient(typeof(IPipelineBehavior<,>), typeof(BehaviorA<,>));
            s.AddTransient(typeof(IPipelineBehavior<,>), typeof(BehaviorB<,>));
        });
        using var scope = provider.CreateScope();

        await scope.ServiceProvider.GetRequiredService<ISender>().SendAsync(new PingQuery("x"));

        log.Should().Equal("A:before", "B:before", "B:after", "A:after");
    }

    [Fact]
    public async Task Validation_short_circuits_before_the_handler()
    {
        using var provider = BuildProvider(s => s.AddAcmePipeline(p => p.UseObservability().UseValidation()));
        using var scope = provider.CreateScope();
        var sender = scope.ServiceProvider.GetRequiredService<ISender>();

        var act = () => sender.SendAsync(new CreateThingCommand(Name: null));

        var thrown = await act.Should().ThrowAsync<ValidationFailedException>();
        thrown.Which.Errors.Should().ContainSingle(e => e.Member == "name");
        provider.GetRequiredService<HandlerCalls>().Count.Should().Be(0);
    }

    [Fact]
    public async Task A_command_dispatched_from_a_command_handler_is_rejected()
    {
        using var provider = BuildProvider();
        using var scope = provider.CreateScope();

        var act = () => scope.ServiceProvider.GetRequiredService<ISender>().SendAsync(new OuterCommand());

        await act.Should().ThrowAsync<NestedCommandDispatchException>();
    }

    [Fact]
    public async Task Sequential_commands_from_the_same_caller_are_allowed()
    {
        using var provider = BuildProvider();
        using var scope = provider.CreateScope();
        var sender = scope.ServiceProvider.GetRequiredService<ISender>();

        await sender.SendAsync(new InnerCommand());
        await sender.SendAsync(new InnerCommand()); // not nested: must not throw
    }

    [Fact]
    public void Calling_AddAcmePipeline_twice_fails()
    {
        var services = new ServiceCollection();
        services.AddAcmePipeline(p => p.UseObservability());

        var act = () => services.AddAcmePipeline(p => p.UseValidation());

        act.Should().Throw<InvalidOperationException>().WithMessage("*exactly once*");
    }
}
```

### 17.3 Behaviors

```csharp
namespace Acme.Shared.Application.Tests;

public sealed class TransactionBehaviorTests
{
    private sealed record SaveCommand : ICommand<Result>;

    private static RequestHandlerDelegate<T> Returns<T>(T value) => _ => Task.FromResult(value);

    private static TransactionBehavior<TRequest, TResponse> Behavior<TRequest, TResponse>(IUnitOfWorkCoordinator uow)
        where TRequest : IRequest<TResponse> =>
        new(uow, NullLogger<TransactionBehavior<TRequest, TResponse>>.Instance);

    [Fact]
    public async Task Success_commits_once()
    {
        var uow = new FakeUnitOfWorkCoordinator { Dirty = true };

        var response = await Behavior<SaveCommand, Result>(uow)
            .HandleAsync(new SaveCommand(), Returns(Result.Success()), default);

        response.IsSuccess.Should().BeTrue();
        uow.CommitCount.Should().Be(1);
        uow.DiscardCount.Should().Be(0);
    }

    [Fact]
    public async Task Failed_result_does_not_commit_and_discards_changes()
    {
        var uow = new FakeUnitOfWorkCoordinator { Dirty = true };
        var failure = Result.Failure(Error.Conflict("orders.not_editable", "Not editable."));

        var response = await Behavior<SaveCommand, Result>(uow)
            .HandleAsync(new SaveCommand(), Returns(failure), default);

        response.IsFailure.Should().BeTrue();
        uow.CommitCount.Should().Be(0);
        uow.DiscardCount.Should().Be(1);
        uow.HasPendingChanges.Should().BeFalse();
    }

    [Fact]
    public async Task Exception_does_not_commit_discards_and_propagates()
    {
        var uow = new FakeUnitOfWorkCoordinator { Dirty = true };

        var act = () => Behavior<SaveCommand, Result>(uow).HandleAsync(
            new SaveCommand(), _ => throw new InvalidOperationException("infra"), default);

        await act.Should().ThrowAsync<InvalidOperationException>().WithMessage("infra");
        uow.CommitCount.Should().Be(0);
        uow.DiscardCount.Should().Be(1);
    }

    [Fact]
    public async Task Query_never_commits_and_discards_stray_changes()
    {
        var uow = new FakeUnitOfWorkCoordinator { Dirty = true };

        var response = await Behavior<PingQuery, string>(uow)
            .HandleAsync(new PingQuery("q"), Returns("pong"), default);

        response.Should().Be("pong");
        uow.CommitCount.Should().Be(0);
        uow.DiscardCount.Should().Be(1);
    }
}
```

El coordinador (que solo guarda los contextos con cambios, que falla si hay dos contextos con cambios y que usa una transacción compartida cuando corresponde) se prueba con contextos EF reales en `03-persistencia-y-unit-of-work.md`.

```csharp
namespace Acme.Shared.Application.Tests;

public sealed class ObservabilityPipelineBehaviorTests
{
    private sealed record FindThingQuery(int Id) : IQuery<Result<string>>;

    private static (ObservabilityPipelineBehavior<FindThingQuery, Result<string>> Behavior, RecordingTracer Tracer, RecordingMetrics Metrics) Create()
    {
        var tracer = new RecordingTracer();
        var metrics = new RecordingMetrics();
        var behavior = new ObservabilityPipelineBehavior<FindThingQuery, Result<string>>(
            new NoOpAppLogger<FindThingQuery>(), tracer, metrics, new FixedRequestContext());
        return (behavior, tracer, metrics);
    }

    [Fact]
    public async Task Business_failure_is_categorized_by_error_type_and_not_recorded_as_exception()
    {
        var (behavior, tracer, metrics) = Create();

        var result = await behavior.HandleAsync(
            new FindThingQuery(1),
            _ => Task.FromResult(Result.Failure<string>(Error.NotFound("things.not_found", "No thing."))),
            default);

        result.IsFailure.Should().BeTrue();
        tracer.Tags.Should().Contain((AcmeTags.ResultCategory, "not_found"));
        tracer.Exceptions.Should().BeEmpty();
        metrics.Increments.Should().Contain("acme.dispatch.failures");
        metrics.Durations.Should().ContainSingle();
    }

    [Fact]
    public async Task Expected_failure_is_rethrown_and_not_recorded_as_exception()
    {
        var (behavior, tracer, metrics) = Create();
        var expected = new ValidationFailedException(nameof(FindThingQuery), [new ValidationFailure("id", "Invalid.")]);

        var act = () => behavior.HandleAsync(new FindThingQuery(0), _ => throw expected, default);

        await act.Should().ThrowAsync<ValidationFailedException>();
        tracer.Tags.Should().Contain((AcmeTags.ResultCategory, "validation"));
        tracer.Exceptions.Should().BeEmpty();
        metrics.Durations.Should().ContainSingle(); // duration recorded on the exception path too
    }

    [Fact]
    public async Task Unexpected_exception_is_recorded_and_rethrown()
    {
        var (behavior, tracer, _) = Create();
        var boom = new InvalidOperationException("boom");

        var act = () => behavior.HandleAsync(new FindThingQuery(1), _ => throw boom, default);

        await act.Should().ThrowAsync<InvalidOperationException>();
        tracer.Exceptions.Should().ContainSingle().Which.Should().BeSameAs(boom);
        tracer.Tags.Should().Contain((AcmeTags.ResultCategory, "exception"));
    }
}
```

Los tests de `OutboxEnqueueBehavior` (encola todos los intents si hay éxito, ninguno si falla, y nada en las queries) están en `04-outbox-e-idempotencia.md` §11.

### 17.4 Test de arquitectura sobre el registro REAL

El test llama al mismo método que usa `Program.cs` (§7.2), así que falla si alguien cambia el registro del host. El pipeline no se reconstruye a mano dentro del test.

```csharp
namespace Acme.ArchitectureTests;

using Acme.Api;
using Acme.Shared.Application.Behaviors;
using Acme.Shared.Application.Dispatch;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;

public sealed class PipelineOrderTests
{
    [Fact]
    public void Api_host_registers_the_canonical_behavior_order()
    {
        var services = new ServiceCollection();
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["ConnectionStrings:Default"] = "Server=unused;Database=unused",
                ["Authentication:Authority"] = "https://login.example.test/tenant",
                ["Authentication:Audience"] = "api://acme-test",
            })
            .Build();

        services.AddAcmeApi(configuration, new FakeHostEnvironment());

        var registered = services
            .Where(d => d.ServiceType == typeof(IPipelineBehavior<,>))
            .Select(d => d.ImplementationType)
            .ToList();

        registered.Should().Equal(
            typeof(ObservabilityPipelineBehavior<,>),
            typeof(ValidationPipelineBehavior<,>),
            typeof(AuthorizationPipelineBehavior<,>),
            typeof(IdempotencyBehavior<,>),
            typeof(TransactionBehavior<,>),
            typeof(OutboxEnqueueBehavior<,>));
    }

    private sealed class FakeHostEnvironment : IHostEnvironment
    {
        public string EnvironmentName { get; set; } = "Testing";
        public string ApplicationName { get; set; } = "Acme.Api";
        public string ContentRootPath { get; set; } = AppContext.BaseDirectory;
        public IFileProvider ContentRootFileProvider { get; set; } = new NullFileProvider();
    }
}
```

Si el WorkerHost también despacha peticiones, se añade el mismo test llamando a su método de registro (`AddAcmeWorker`). Si no puedes extraer el método, la alternativa es `WebApplicationFactory<Program>` con `ConfigureTestServices(s => captured = s.ToList())`. Ese callback se ejecuta después del registro de `Program.cs` y por tanto ve el registro real, pero es más lento porque arranca el host.

Las reglas relacionadas (un handler por petición, los comandos devuelven `Result`, ningún handler usa `ISender`, `IDispatcher` ni `IOutboxWriter`) están en `06-testing-y-reglas-de-arquitectura.md`.

---

## Checklist de implementación

**Nivel 1 – Base**
- [ ] `Acme.Shared.Contracts`: `Result`, `Result<T>` (con conversiones implícitas desde `T` y desde `Error`), `IValueResult`, `Error`, `ErrorType` (con `Forbidden`), `IRequestContext` y los puertos de observabilidad de `01`.
- [ ] `Acme.Shared.Application`: mensajes invariantes (`IRequest<T>` sin `out`), handlers, `IPipelineBehavior`, `RequestHandlerDelegate`, `Unit`, `ISender`/`IDispatcher` y `Dispatcher` con ejecutores en caché y guarda de comandos anidados.
- [ ] `AddAcmeDispatch()` en el host y `AddRequestHandlers(assembly)` en cada módulo.
- [ ] `IValidator<T>`, `IAsyncValidator<T>`, `ValidationFailure` y `ValidationFailedException` (con `Errors`) en `Acme.Shared.Application.Validation`.
- [ ] Behaviors:
  - [ ] Observability: categoría del resultado real y duración en todos los caminos.
  - [ ] Validation: agrega todos los fallos.
  - [ ] Authorization: atributo opcional.
  - [ ] Transaction: delega en `IUnitOfWorkCoordinator`; commit solo si hay éxito, descarta los cambios si falla o lanza.
- [ ] `PipelineStage` + `AddAcmePipeline(...)`, llamado una sola vez desde `AddAcmeApi(...)`.
- [ ] `Program.cs` delega en `AddAcmeApi(...)`, que recorre `AcmeModules.All` (`RegisterServices`); el mismo listado mapea los endpoints.
- [ ] `RequestContext` y `CurrentUserAccessor` Scoped. Middlewares en el orden de §11.
- [ ] `PermissionDeniedExceptionHandler` (403) registrado por `AddAcmeExceptionHandling` (`01` §11.4).
- [ ] Tests:
  - [ ] Orden del dispatcher, cortocircuito de la validación y comandos anidados.
  - [ ] Transacción: commit, sin commit, descarte y queries.
  - [ ] Observabilidad: fallo de negocio, fallo esperado y excepción.
- [ ] Test de arquitectura del orden sobre el registro real del host.

**Nivel 2 – Módulos**
- [ ] Cada módulo implementa `IProvidesAuthorizationPolicies`, y el host las une con `AcmePolicies.GeneralPolicies` en `AddAcmeAuthorizationPolicies`.
- [ ] `AddAcmeAuthentication` lee `Authentication:Authority` y `Authentication:Audience`, con `MapInboundClaims = false`.
- [ ] El módulo `Authorization` implementa `IIdentityResolver` e `IUserPermissionsQuery`, con caché por scope.
- [ ] `IUnitOfWorkCoordinator` registrado con todos los contextos escribibles del scope (ver `03` §6-§7).

**Nivel 3 – Avanzado**
- [ ] `IReplayableCommand : ICommand<Result<OperationSyncResult>>`, y `UseIdempotency()` entre Authorization y Transaction.
- [ ] `OutboxIntent` e `IHasOutboxIntents` en Contracts, y `OperationSyncResult.OutboxIntents` con `[JsonIgnore]` (ver `04` §4).
- [ ] `UseOutboxEnqueue()` va el último, y ningún handler inyecta `IOutboxWriter`.
- [ ] El WorkerHost inicializa el `RequestContext` (y el usuario, si aplica) para cada mensaje.

## Errores a evitar

- **Hacer covariante `IRequest<out TResponse>`.** `SendAsync<object>(query)` compila, pero el dispatcher busca un handler con otro tipo de respuesta y falla en ejecución. Hazlo invariante y comprueba el tipo declarado.
- **Usar reflexión (`MethodInfo.Invoke`) en cada llamada.** Cuesta en cada petición y envuelve las excepciones en `TargetInvocationException`; si no se desenvuelven, el manejador de 400 no reconoce la validación. Usa ejecutores tipados en caché.
- **Aceptar sin avisar dos handlers para la misma petición.** DI se queda con el último registrado. Falla en el momento de registrar.
- **Llamar a `GetTypes()` sin capturar `ReflectionTypeLoadException`.** Un solo tipo que no carga tumba el arranque.
- **Telemetría que marca como éxito todo lo que no lanza.** Los 404 y 409 de negocio desaparecen de las métricas. Mira el `Result`, y registra la duración también cuando hay una excepción.
- **No dejar rastro de los fallos esperados.** Una validación rechazada no es un error, pero debe dejar un log Info y su métrica.
- **Mensajes de log con `{Marcador}` que el logger no rellena.** El texto sale literal. Con `IAppLogger` usa mensajes fijos y pon lo variable en tags; con `ILogger`, usa `[LoggerMessage]`.
- **Escribir un log Info en cada petición desde un behavior que no hace nada** (por ejemplo, una autorización inerte). Es ruido y cuesta. No escribas logs en el camino de paso.
- **Usar `typeof(T).Name` como clave de negocio** (idempotencia o comando guardado). Dos módulos con una clase del mismo nombre chocan. Usa `FullName`.
- **Llamar "transacción" a guardar varios contextos seguidos.** Dos `SaveChanges` no son atómicos. El coordinador exige un solo contexto con cambios por comando, salvo una transacción compartida explícita.
- **No descartar los cambios cuando el `Result` falla.** Si otro código del scope guarda después, persiste un cambio que el negocio había rechazado.
- **Despachar un comando desde un handler.** El `TransactionBehavior` interior guarda los cambios a medias del exterior. Usa un orchestrator (`07-orchestrators.md`) y la guarda del dispatcher.
- **Respuestas de comandos reintentables que no pueden declarar efectos de outbox**, lo que obliga al handler a llamar al productor a mano. `OperationSyncResult` implementa `IHasOutboxIntents` y sus intents no se serializan.
- **Detectar los intents de outbox por el tipo genérico estático `T` de `Result<T>`.** Si `T` es una clase base y el valor real implementa la interfaz, el intent se pierde sin avisar. Mira el valor en tiempo de ejecución.
- **Comprobar en tiempo de ejecución que un comando reintentable devuelve `Result<OperationSyncResult>`.** Hazlo en compilación con `IReplayableCommand : ICommand<Result<OperationSyncResult>>`.
- **Añadir un enum de clasificación que nadie lee** (`Replayable`/`OnlineOnly`). La clasificación es implementar o no `IReplayableCommand`.
- **Devolver `ErrorType.Validation` sin el diccionario `errors`** cuando la validación lanzada sí lo incluye. El cliente espera `errors` en el tipo `validation`, así que los dos caminos deben producir la misma forma.
- **No tener `ErrorType.Forbidden`.** Un 403 de negocio acaba convertido en `Failure` y sale como 500.
- **Comprobar el orden del pipeline sobre una copia dentro del test.** Si el host cambia, el test sigue en verde. Llama al método de registro real.
- **Dejar que el orden dependa del orden de llamada de `UseXBehavior()`.** Una reordenación al editar `Program.cs` cambia el comportamiento sin que nadie lo note. Usa etapas fijas (`PipelineStage`).
- **Hacer que la capa HTTP referencie el proyecto de behaviors solo para conocer `ValidationFailedException`.** Ponla en `Acme.Shared.Application.Validation`.
- **Registrar `IRequestContext` solo en la API.** Un worker que despacha peticiones no puede resolver los behaviors. La implementación va en `Acme.Shared.Application` y se registra en cada host.
- **Inyectar `ICurrentUser` en endpoints sin permiso cuando solo lo rellena el manejador de permisos.** Resuelve el usuario en un middleware para cualquier petición autenticada, y lanza una excepción clara si no hay usuario.
- **Pasar `CancellationToken.None` a las consultas de permisos.** Usa `HttpContext.RequestAborted`, que tienes en `context.Resource`.
- **Documentar un orden de behaviors distinto del que tiene el código** (por ejemplo, poner la observabilidad al final). Mantén una sola fuente de verdad: `PipelineStage`.
