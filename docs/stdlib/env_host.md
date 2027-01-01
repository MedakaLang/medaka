# env_host

The environment primitives under a second name, for `env` to call.

This is a support module, written for the library itself and its tests. Programs rarely import it.

A program has no use for this module. Call `env`, or the primitives
themselves, which are in scope without an import: `argsRaw` here is the
primitive `args`.

## `argsRaw`

```
argsRaw : Unit -> List String
```

The primitive `args`.

[Source of `argsRaw`](../../stdlib/env_host.mdk#L8)

## `currentDirRaw`

```
currentDirRaw : Unit -> <Env> Result String String
```

Types: [`Result`](core.md#result)

The primitive `currentDir`.

[Source of `currentDirRaw`](../../stdlib/env_host.mdk#L13)

## `executablePathRaw`

```
executablePathRaw : Unit -> <Env> String
```

The primitive `executablePath`.

[Source of `executablePathRaw`](../../stdlib/env_host.mdk#L18)

