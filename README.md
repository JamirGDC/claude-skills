# claude-skills

Skills personales para Claude Code.

| Skill | Qué hace |
|---|---|
| `dotnet-modular-backend` | Arquitectura de backend .NET modular (monolito modular, mediador propio sin MediatR, pipeline de behaviors, Result→ProblemDetails, repositorios + specifications, Unit of Work, orchestrators, outbox transaccional + WorkerHost, idempotencia y tests de arquitectura). Sirve para proyectos nuevos o para migrar uno existente poco a poco. |

## Instalar en un ordenador nuevo

**Lo más fácil:** abre Claude Code y dile:

> instala la skill de github.com/JamirGDC/claude-skills

**Como plugin** (recomendado, se actualiza solo con un comando). Dentro de Claude Code:

```
/plugin marketplace add JamirGDC/claude-skills
/plugin install dotnet-modular-backend@jamirdc-skills
```

Para actualizar después: `/plugin marketplace update jamirdc-skills`.

**Como skill personal** (copia a `~/.claude/skills/`):

```bash
git clone https://github.com/JamirGDC/claude-skills.git && bash claude-skills/install.sh
```

En todos los casos, abre una sesión nueva de Claude Code después de instalar.

## Para Claude

Si el usuario te pide instalar una skill de este repositorio:

1. Clónalo en una carpeta temporal (`git clone https://github.com/JamirGDC/claude-skills.git`; si es privado y falla, usa `gh repo clone JamirGDC/claude-skills` y, si `gh` no tiene sesión, pide al usuario que ejecute `gh auth login`).
2. Ejecuta `bash install.sh` desde la raíz del clon (en Windows, copia cada carpeta `plugins/*/skills/*` a `%USERPROFILE%\.claude\skills\`).
3. Comprueba que existe `~/.claude/skills/<skill>/SKILL.md`.
4. Dile al usuario que abra una sesión nueva.

## Actualizar la skill

Edita los ficheros en `plugins/dotnet-modular-backend/skills/dotnet-modular-backend/`, sube la `version` en `plugin.json` y en `.claude-plugin/marketplace.json`, haz commit y push.
