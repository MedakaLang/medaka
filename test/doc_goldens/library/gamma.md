# gamma

## `Widget`

```
data Widget
  = Widget Int
```

A tiny type declared HERE.

Instances: [`Sizeish`](#sizeish-widget)

## `Sizeish`

```
interface Sizeish a
  sizeOf : a -> Int
```

Anything with a size.

Implemented by: `Array`, [`Widget`](gamma.md#widget)

## Instances

### `Sizeish Widget`

```
impl Sizeish Widget
```

Types: [`Sizeish`](#sizeish), [`Widget`](#widget)

Stays on `gamma`: gamma declares `Widget`.

