# owner

## `Countish`

```
interface Countish a
  countOf : a -> Int
```

Anything with a count.

Implemented by: `Gadget`

## `mkGadget`

```
mkGadget : Int -> Int
mkGadget n
```

Make a `Gadget`.  Private return type, so the entry renders the name.

## Instances

- `Gadget`: [`Countish`](#countish-gadget)

### `Countish Gadget`

```
impl Countish Gadget
```

Types: [`Countish`](#countish)

Must stay on `owner`: `owner` DECLARES `Gadget`, privately.

