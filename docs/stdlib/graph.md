# graph

Directed graphs held in a `Map k (List k)`, each key mapped to the
nodes it has an edge to.

Import it in either form:

```
import graph                    -- Graph.topologicalSort
import graph.{topologicalSort}  -- topologicalSort
```

An edge from one node to another means that the first depends on the
second. The nodes of a graph are its keys and every node named in one of
its lists; a node that appears only in a list has no edges of its own.
Duplicate edges and edges from a node to itself are allowed.

The functions that order nodes list each node after everything it
depends on, the order in which to build them. The order is fixed by the
graph alone: the nodes are visited depth first, starting from the keys
in ascending order and following each node's edges in ascending order of
their targets, so reordering a list or repeating an edge changes no
result.

## Reachability

### `reachable`

```
reachable : Ord k => List k -> Map k (List k) -> Set k
reachable starts g
```

Types: [`Ord`](core.md#ord), [`Map`](map.md#map-1), [`Set`](set.md#set-1)

The nodes reachable from the starting nodes by following edges,
the starting nodes included.

A starting node that is not a key of `g` is still in the result.

```medaka
> reachable [1] (Map.fromList [(1, [2]), (2, [3]), (4, [1])])
fromList [1, 2, 3]
> reachable [5] (Map.fromList [(1, [2])])
fromList [5]
```

[Source of `reachable`](../../stdlib/graph.mdk#L68)

## Components

### `stronglyConnected`

```
stronglyConnected : Ord k => Map k (List k) -> List (List k)
stronglyConnected g
```

Types: [`Ord`](core.md#ord), [`Map`](map.md#map-1)

The strongly connected components: the groups of nodes that all reach
each other.

Every node is in exactly one group, and each group's nodes are
ascending. A group comes after every group it depends on; groups that do
not depend on each other come in the order a depth-first walk from the
keys in ascending order finishes them.

```medaka
> stronglyConnected (Map.fromList [(1, [2]), (2, [1, 3]), (3, [])])
[[3], [1, 2]]
> stronglyConnected (Map.fromList [("b", ["a"]), ("c", ["c"])])
[["a"], ["b"], ["c"]]
```

[Source of `stronglyConnected`](../../stdlib/graph.mdk#L119)

## Ordering

### `topologicalSort`

```
topologicalSort : Ord k => Map k (List k) -> Result (List k) (List k)
topologicalSort g
```

Types: [`Ord`](core.md#ord), [`Map`](map.md#map-1), [`Result`](core.md#result)

Every node once, each after everything it depends on, or `Err` with
the nodes of a cycle.

The order is the order of `stronglyConnected`. A cycle is a group of
more than one node that all reach each other, or a single node with an
edge to itself; the `Err` holds the first such group `stronglyConnected`
lists, ascending.

```medaka
> topologicalSort (Map.fromList [("app", ["lib", "log"]), ("lib", ["log"])])
Ok ["log", "lib", "app"]
> topologicalSort (Map.fromList [(1, [2]), (2, [3]), (3, [2])])
Err [2, 3]
```

[Source of `topologicalSort`](../../stdlib/graph.mdk#L211)

## Transformation

### `transpose`

```
transpose : Ord k => Map k (List k) -> Map k (List k)
transpose g
```

Types: [`Ord`](core.md#ord), [`Map`](map.md#map-1)

The graph with every edge reversed.

Every node of `g` is a key of the result, so a node no edge points to
maps to `[]`. Each list is ascending, and a duplicate edge appears once.

```medaka
> transpose (Map.fromList [(1, [2, 3]), (2, [3, 3])])
fromList [(1, []), (2, [1]), (3, [1, 2])]
```

[Source of `transpose`](../../stdlib/graph.mdk#L249)

