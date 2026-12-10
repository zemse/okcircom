# Feature contract v1

Status: B15 frozen. Feature lanes B16 (functions), B17 (arrays), B18 (sugar), B20 (tags) and B21 (buses) implement against these declarations without editing `src/api/`, `build.zig`, `src/root.zig` or the core stage files. A lane needing a new hook, host method or AST variant asks the coordinator; the change lands serially (B19 for tags and buses) and reruns every lane's tests. [Core contract](core-v1.md) rules (ownership, failure, determinism) apply unchanged.

## Lanes and ownership

`api.features.Lane` lists the lanes in dispatch order: `functions`, `tags`, `arrays`, `sugar`, `buses`. Tags precede arrays (B21b) so the tags lane is offered every statement and member read of the bodies it follows, loop bodies and main included, before the arrays lane takes them. `api.features.owner(node.data)` names the lane owning a feature node; core nodes have none.

| Lane | Bucket | Owns |
| --- | --- | --- |
| functions | B16 | `function` roots, calls resolving to functions, `return_statement`, `while_statement`, `for_statement` (its initializer may be an `initialization`); B26e: calls over stale cells run at run time unless every execution computed the same scalar; B26f: so do calls whose body computed known values from its own stale cells (again with those cells unknown), and calls whose body ran a `log` or an `assert` over an unknown value (in a function body or unknown ternary arm, any call whose code logs); B26g: calls `clean_sugar` moves run before their statement, once before an `if` or loop whose body is not a block (`hoist.zig`) |
| arrays | B17 | `array_literal`, plus array forms the core leaves unsupported: unknown indexes, shape-changing variable stores, array template arguments, partial component arrays, smaller-than-target signal stores; B26c: reads that leave dimensions and inline switches over arrays with an unknown index or condition (one `NonQuadratic` cell at constraint generation, the selected array in the witness) as values, inline array elements and stores |
| sugar | B18 | `tuple`, `underscore`, `parallel`, `anonymous_component` (also as a statement), `template.parallel`, and assignments whose target is not a variable access (multiple substitutions) |
| tags | B20 | `declaration.tags`, tag reads and writes through `member` |
| buses | B21 | `bus_definition`, `declaration.bus`, bus field `member` chains; B26c: reads and own-bus stores through unknown indexes |

A node no handler accepts fails as `UnsupportedFeature` with `api.features.unsupported(lane)`, at the first stage that meets it. Owners cannot be inferred for calls and multiple substitutions from the node alone; the lane checks resolution itself.

## AST

`api.Node` declares every pinned v2.2.3 construct. B07/B08 parse the whole grammar into these variants, so lanes never parse. Custom templates (B42) are core, not a lane: `pragma custom_templates` is a `pragma` holding its token, `template.custom`, `template.extern_c` and `template.parameter_span` (circom's `arg_location`) are defaulted fields, and `src/semantic/custom.zig` and the core stages own the rest:

- `literal: FieldElement`: a parser-synthesized constant. `x++`/`x--` are `x = x + 1`/`x = x - 1` with a literal one, as `ast_shortcuts::plusplus`/`subsub`.
- `string: Span`: a whole `log` string argument, quotes included.
- `initialization: []const NodeId`: the declarations and assignments one declaration splits into where no block can splice them (`parseStatement`, `for` initializers). No new scope.
- `array_literal`, `tuple` (two or more elements), `underscore`, `parallel: NodeId`, `anonymous_component: { template, arguments, inputs: []ComponentInput }`, `bus_definition`.
- Defaulted fields: `declaration.tags`, `declaration.bus` (the bus type name or call), `template.parallel`.
- `declaration.anonymous` (B19): an anonymous component created inside a loop, as the sugar lowering hoists it (`VariableType::AnonymousComponent`). Its one dimension is the loop's `anon_var_{line}_{offset}` counter, never evaluated; the core declares an empty component array and `Executor.reserveAnonymous` adds the cell each creation `name[counter] = T(...)` addresses, so `.sym` names it `T_{line}_{offset}[k]` as the reference does.
- `assignment.target` is any expression. A tuple declaration `var (a, b) = e` is the declarations followed by one assignment to `tuple(a, b)`, as `split_declaration_into_single_nodes_and_multisubstitution`.

The parser accepts buses since B19 (see [Tags and buses context](#tags-and-buses-context-b19)). Sinks copy every variable-length payload, `ComponentInput` lists included (`semantic.copyNode`).

## Stages and hooks

Each lane root exports three handler values, all-null in the bootstrap stubs:

```zig
pub const lowering: api.features.Lowering = .{};
pub const analysis: semantic.Handler = .{};
pub const elaboration: elaborate.Handler = .{};
```

`src/root.zig` collects them into `registered_features` and threads them through `compile`, `compileSources`, `compileFiles` and `okcircom`. Within a stage, handlers are offered work in lane order and the first to accept wins; a null hook declines. Lane dependencies are pre-registered: `semantic`, `elaborate`, `witness_plan`, `field`, `algebra`.

| Stage | Hook | Contract |
| --- | --- | --- |
| Lowering | `Lowering.lowerFn(context, allocator, Program, *Diagnostic) Failure!?Owned(Program)` | Runs after parsing, before semantic analysis, each lane on the previous result. Null means unchanged. The result is standalone (`semantic.copyProgram` helps). Failures report stage `semantic`, code `lowering`. |
| Semantic | `semantic.Handler.definition(context, *Analyzer, NodeId) Failure!bool` | Offered `function` and `bus_definition` roots and `parallel` templates during structure checks. True accepts: the lane owns that function or bus; a parallel template then continues as core. |
| Semantic | `semantic.Handler.node(context, *Analyzer, Visit, NodeId) Failure!?Outcome` | Offered every statement and expression node of every walk before the core. `Visit` names the walk (`shape`, `wires`, `symbols`, `returns`, `infer`, `inference`, `apply_inference`, `types`, `knownness`, `tag`, `unknown_index`, `uses`, `constant`) and carries its state; `Outcome` returns that walk's result (`none` for statement walks). Recurse with `Analyzer.visitStatement`/`visitExpression`. A wrong outcome is `malformed_program`. |
| Semantic | `semantic.Handler.phase(context, *Analyzer, Phase, ?NodeId) Failure!void` | B41b. Every lane's hook runs at each check_types.rs pass it owns definitions in (`symbols`, `template_level` with the template root, `function_level`, `bus_level`, `function_decorators`, `bus_decorators`, `types` after main is typed), in lane order. Rejections there collect through `Analyzer.note` (and `reject`) and the pass fails once all ran, as circom reports every error of a pass; walks continue past a collected rejection where circom does (`absorb`, `typeOrNull`). |
| Elaboration | `elaborate.Handler.definition(context, *Executor, NodeId) Failure!bool` | Offered `function` and `bus_definition` roots by `prepare`. |
| Elaboration | `elaborate.Handler.statement(context, *Executor, *Frame, NodeId) Failure!bool` | Offered every statement before the core executes it. A `return` sets `Frame.returned`; `Executor.statements` stops a block while it is set. |
| Elaboration | `elaborate.Handler.expression(context, *Executor, *Frame, NodeId) Failure!?Value` | Offered every expression before the core evaluates it. |
| Elaboration | `elaborate.Handler.finish(context, *Executor, *Frame) Failure!void` | B21b. Offered every template body `Executor.execute` ran, main included, after its last statement and before the core checks its components' inputs. Every lane's hook runs, in lane order; the tags lane checks main's components waiting for tagged inputs here. |
| Witness plan | `Instruction.call`, `Instruction.return`, `Plan.functions`, `witness.Function` | Function code reached by `call`: arguments in the first locals, results flattened row-major, no signal or component access. Handlers append functions to `Executor.functions`; `elaborate` publishes them. B12 validates arity, range, placement and purity; B23 rejects plans it cannot run. |

Host API: the `pub` methods and types of `semantic.Analyzer` (`src/semantic/analysis.zig`: walks, `reject`, `unsupported`, `get`, `canon`, `path`, `designate`, `constant`, scope types) and `elaborate.Executor` (`src/elaborate/execute.zig`: `statement`, `statements`, `eval`, `read`, `assignSignal`, `declare`, `fail`, `unsupported`, `scalar`, `constant`, `Frame`, `Emitter`, `Value`, `cellCount`, `locate`) are the frozen host surface. Handlers may read and mutate walk state through them; they must keep the reference evaluation and declaration order, never reorder signals or rows, and report rejections through the host so codes and spans reach `Report`. Per-compilation lane state lives in `Analyzer.lanes` and `Executor.lanes` (B19), one slot per lane allocated from that stage's `scratch`, never in globals or thread-locals; state of one body under execution lives in its `Frame.lanes` slot, which ends with the frame. Lane state reachable from a call frame must not grow there (B50): a function body allocates from `Executor.frames`, which the call frees when it leaves only known values and no new lane slot, so a map or list filled inside a call dangles; size it when the lane slot is created or before any body runs (the arrays lane's per-template loop flags, the functions lane's constant expansions). `Frame.stale` (B26e) is the arrays lane's stale cells (known values whose witness value may differ after a folded store) offered to the other lanes: whether a register holds one, and a record of an expression's executions whose code becomes the constant when every execution computed the same value; the functions lane calls through it. B26f adds `used` (the frame computed a known value from stale cells) and `keep` (a call kept for its `log`, dropped only inside an enclosing expression that always computed one value), and `Frame.runtime`, set on a function body run only for its witness code, where the arrays lane leaves stale cells unknown.

Elaboration memory (B24a): unless the program uses tags or buses (`Executor.deferring` false), the cells of values `eval` returns come from `Executor.transient` and are freed when the enclosing statement or known loop condition ends; a handler keeping a value longer copies its cells and index slices to `scratch`. `Emitter.constant` returns a virtual register that `Emitter.emit` replaces with a real one when an instruction reads it, and stores wait until their local is loaded, a branch or loop runs or emission leaves the block, so handlers emit only through `Emitter.emit` and never read or cut blocks for code they did not open. A function call whose result is known frees its frame unless it added a witness function or a lane state.

## Test adapters

- `circom.compileSourcesWith(allocator, sources, options, clock, report, *const Features)` runs the whole pipeline with any handler set; start from `circom.registered_features` and `set` one lane. Every lane test root imports `circom`.
- `semantic.analyzeWith` and `elaborate.elaborateWith` run one stage with explicit extensions.
- `tests/integration/features.zig` shows a claimed construct (`one()`) through every walk and a lowering (`parallel e` to `e`), each matching the equivalent core program byte for byte.

A completed lane sets `bootstrap_stub = false`, makes `checkSupport` succeed and replaces its fail-closed test with acceptance and rejection fixtures, captured with `tools/reference/capture.sh` on the host reference.

## Tags and buses context (B19)

Status: B19 frozen. B20 (tags) and B21 (buses) run in parallel against this section and edit only `src/features/<lane>/` and `tests/features/<lane>/`; anything else they need is a serial coordinator change.

### Syntax and ownership

- The parser accepts every pinned tag and bus form: `declaration.tags`, `bus_definition` roots (parameters optional), and `declaration.bus` for every `BusHeader` (`B x`, `B(args) x`, `B input x`, `input B(args) x`, tags after the header). `declaration.bus` is the bus type as a `name` or `call` node; an initializer becomes the following `<==` or `<--` assignment, as for signals. There is no tuple form for buses.
- Without the owning lane, semantic analysis fails closed: `bus_definition` and `declaration.bus` as `UnsupportedFeature` at stage `semantic`, tags through `api.features.unsupported(.tags)`.
- A declaration with both `bus` and tags belongs to buses (`api.features.owner`). Tag reads and writes through a member chain rooted at a bus signal also belong to buses. The tags lane, offered nodes first in lane order, declines both: a bus symbol is a `semantic.Typed` with `bus` set during typing, and in elaboration an `OwnSignal` with `layout` set.

### Types

- `api.Type.bus` names a bus by ordinal among bus definitions in root order; arrays of buses use `Type.array` over it.
- `semantic.Folded.bus` (`bus`, `dimensions`) is the folded type of a bus expression; only the buses lane produces it. Core and other lanes treat it as the reference does where they meet it (a bus as a template or function argument is T2029, assigned to a plain signal or variable T2059 (B21b; the reference's `WrongTypesInAssignOperationBus`), to a component T2057); the arrays lane types an inline array whose first element is a bus as a bus array (T2034 for other buses or signals among its elements) and the buses lane elaborates it.
- `semantic.Typed.bus` marks a bus symbol in the typing scope.

### Specialization

Component instances need no extra hook. A lane intercepts `c = T(...)` and the input assignments of its components with the statement hook, as the arrays lane does for array arguments, and executes a child with `Executor.execute` (scalar parameters) or its own frame. Rules:

- Instances are reused by `(template, Node.params)`. The core key is one entry per scalar parameter; the arrays key is, per parameter, its dimension count, lengths and cells. A lane extending a key (input tag values, bus parameters) appends `std.math.maxInt(u256)`, its lane ordinal, then its own entries; no field residue or array length equals that marker.
- Deferred creation (the reference runs a component with tagged inputs only once every tagged input is assigned) belongs to the tags lane, which keeps its pending cells in `Executor.lanes`.
- Per-instance data a child needs at its declarations (input tag values) passes through the lane's `Executor.lanes` slot; the child's declarations are offered to the same lane's statement hook.
- `Executor.lend`/`reclaim` share the caller's condition states with the child, `adopt`/`release` take them in a frame the lane builds itself, as the reference keeps one `conditions_state` across template calls.

### Unknownness

The semantic `tag`, `knownness`, `unknown_index` and `uses` walks and the elaboration expression hook are offered every `member` node before the core, so tag values and bus fields get their knownness and values from their lane. Lane state lives in `Analyzer.lanes` and `Executor.lanes`. Tag rules the reference checks while generating constraints use the elaboration codes below.

### Flattening

A bus signal is one `OwnSignal` whose `layout` lists the cell name suffixes in the reference's flattened order (`.a`, `.b[0]`, `.c.d`, row-major over bus arrays first). `finish` names cell `i` as the signal name followed by `layout[i]` and gives the signal `layout.len` cells and keys whatever its `dims`, which only the lane interprets. Signals keep the core's kind order (outputs, public inputs, private inputs, intermediates) and declaration order within a kind. A child's flattened inputs and outputs are its `Node.declared` entries and the matching `Node.locals` names. `tests/integration/features.zig` shows a stand-in lane flattening a signal into `x.a` and `x.b`.

### Codes

- Semantic, tags: `wrong_signal_tags` T2040, `invalid_signal_tag_access` T2047, `invalid_tag_access` T2048, `output_tag_cannot_be_modified_outside` T2048-A, `input_tag_cannot_be_modified_outside` T2048-B, `input_tag_cannot_be_accessed_outside` T2048-C, `invalid_tag_access_after_array` and `unreachable_tags` T2049, `main_component_with_tags` T2051, `non_valid_tag_assignment` T2062 (B21b, raised in the knownness walk at the value's span).
- Semantic, buses: `undefined_bus` T2052, `unknown_bus` T20467, `invalid_argument_in_call_bus` T2029, `invalid_array_type_different_buses` T2034, `wrong_types_in_assign_operation_array_buses` T2058, `wrong_types_in_assign_operation_bus` and `wrong_types_in_assign_operation_different_bus` T2059, `bus_wrong_number_of_arguments` BU01, `invalid_argument_in_bus_instantiation_t` BU02, `invalid_argument_in_bus_instantiation_b` BU03, `invalid_signal_access_in_bus` BU04, `must_be_same_bus` BU05, `must_be_bus` BU06.
- Elaboration (T3001): `tag_assignment_in_unknown`, `non_valid_tag_assignment`, `missing_tags`, `tag_after_init`, `tag_twice`, `tag_input_twice`, `tag_input`, `tag_not_initialized`, `multiple_sizes_inline_buses`, `different_buses_inline`. A lane may replace the message with the reference's formatted one after `Executor.fail`.
- Assignment errors (T3001) are elaboration codes only: a lane raises the core's `assignment_input`, `assignment_output` and `signal_assigned_twice` through `Executor.fail` in execution order, as execute.rs does. `semantic.Code` has no assignment codes and no `stage`.

### Test adapters

- `circom.compileSourcesWith` for artifacts, `circom.elaborateSourcesWith` for the raw circuit and witness plan (validate it with `witness_plan.validate`), `semantic.analyzeWith` and `elaborate.elaborateWith` for one stage.
- Fixtures follow `tests/features/<lane>/fixtures` and `captures`, captured with `tools/reference/capture.sh` and summarized in the lane's `repeatability.json`. A nonterminating reference run is a `reference_timeout` capture under a short `TIMEOUT_MS`, as `tests/integration/mixed.zig` gates `timeout_mixed_nonterminating`.
