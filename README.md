# Behaviour graph

Editor tree → compiler → flat program → VM. No editor UI: behaviours are built
by constructing `NodeData` in code, which is deliberate — the registry is the
source of truth for editor dropdowns, inspector forms and the test panel, so
building the UI first would mean building all of that twice.

	godot --headless --path . --script res://scripts/graph/tests.gd
	python3 model_check/compiler_semantics.py

## Files

| file | role |
|---|---|
| `opcodes.gd` | opcode table: arity, typing, cost, per-ant state size |
| `var_registry.gd` | the single registration site (§8.6), plus the contract test |
| `node_data.gd` | editor-side tree. Dumb by design; the runtime never sees it |
| `program.gd` | the compiled artefact — packed arrays only |
| `compiler.gd` | type check, constant fold, hash-cons, hoist, allocate state |
| `vm.gd` | one pass per ant producing all three output sets |
| `tests.gd` | headless suite including the determinism harness |

## What the model check established

`model_check/compiler_semantics.py` runs a reference tree-walking evaluator
against the compiled flat program on 300 random graphs × 400 ticks. All match.

Two things came out of it:

**The exactly-once rule is load-bearing, not free.** Dropping it changed the
answer in **34% of random graphs**. §4.5 reads like an optimisation note; it is
a correctness requirement, because a `delay` reached by two paths advances its
timer twice and produces a duration the player never asked for.

**Splitting rules and emitters into separate programs breaks timing.** A 0.1 s
delay consumed by both a rule and an emitter fires after 4 ticks instead of 7
when the two compile separately but share node state. That is why §3.4 insists
on one topological order with one slot array and three output sets, and why
`compile()` takes rules, emitters and posture together rather than one at a time.

**Durations are integer ticks, decided here.** The reference run exposed that
accumulating `1/60` six times lands just below `0.1`, so a 0.1 s delay silently
took 7 ticks. Durations now convert to integer ticks at compile time and the VM
counts ticks. This also removes a float-accumulation path from the determinism
surface (§3.1).

## What is deliberately absent

No editor UI, no serialisation, no short-circuit reordering, no cache
invalidation by channel version (§8.3 — the masks are computed and stored, but
nothing consumes them yet), no wiring into `HarnessSim`. The next step is to
replace `HarnessSim._decide` with a compiled program and confirm the four
hardcoded brains reproduce their measured numbers.
