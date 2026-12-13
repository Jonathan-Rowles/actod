# Actor Registry

The actor registry maps PIDs to actor pointers. It supports lookup by PID (O(1)) and by name (hash-based).

## PID Structure

PIDs are 64-bit identifiers encoding the node, actor type, generation, and index:

```
[node_id:16][actor_type:8][generation:16][index:24]
```

- **node_id**: 0 = reserved, 1 = local, 2+ = remote nodes
- **actor_type**: User-defined type tag (0 = untyped, 1-255)
- **generation**: Incremented on reuse to detect stale PIDs
- **index**: Position in the registry array

## Lookup

```odin
// By name
pid, ok := act.get_actor_pid("my_actor")

// Get name from PID
name := act.get_actor_name(pid)

// Check if local
is_local := act.is_local_pid(pid)

// Get node
node_id := act.get_node_id(pid)

// Get actor type
actor_type := act.get_pid_actor_type(pid)
```

`get_actor_name` returns a borrowed string that points into the actor's memory, without allocating. It stays valid while that actor is alive, renames included (a concurrent rename yields the old name or the new one, never a mix), and can be reclaimed once the actor stops, so copy it if you keep it. It returns `"<unknown>"` for a pid that is not a live local actor.

## Listing Actors

```odin
actors, err := act.list_actors(context.temp_allocator)
for &actor in actors {
    name := string(actor.name[:actor.name_len])
}
```

`list_actors` returns one `Actor_Info` per live local actor. The caller owns the slice. Call it while the node is up.

- `name`: cut to `ACTOR_INFO_NAME_BYTES`.
- `worker`: the pool worker's index, or -1 when it has none.
- `own_thread`: the actor's own OS thread, or 0.
- `mailbox_size`: messages waiting from other workers. Same-worker and system messages are not counted.
- `own_arena`: the actor's memory when it is outside the slab, else nil.
- `spill`: extra memory taken once the arena was full, else nil. `spill_committed` is how much is committed.

Do not read through `own_arena` or `spill`. The actor may already be gone.

## Capacity

The registry starts at a configurable size (default 256) and doubles whenever it fills, up to a hard ceiling of 1M entries. Growth commits more of an address range that was reserved up front, so raising the initial size only avoids the first few doublings; it does not change the ceiling.

```odin
act.make_node_config(
    actor_registry_size = 256,   // initial capacity (power-of-2)
)
```

---
[< Hot Reload](11_hot-reload.md) | [Test Harness >](13_test-harness.md)
