# env_host

The environment primitives under a second name, for `env` to call.

`env` defines `args`, `currentDir` and `executablePath` itself, so inside
`env` those names are its own and the primitives cannot be written. Each
function here is the primitive. A program calls `env`, or the primitive by
its own name.

## `argsRaw`

```
argsRaw : Unit -> List String
```

The primitive `args`.

## `currentDirRaw`

```
currentDirRaw : Unit -> <Env> Result String String
```

The primitive `currentDir`.

## `executablePathRaw`

```
executablePathRaw : Unit -> <Env> String
```

The primitive `executablePath`.

