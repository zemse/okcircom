# Feature contract v1

Status: B15 frozen. Feature lanes B16 (functions), B17 (arrays), B18 (sugar), B20 (tags) and B21 (buses) implement against these declarations without editing `src/api/`, `build.zig`, `src/root.zig` or the core stage files. A lane needing a new hook, host method or AST variant asks the coordinator; the change lands serially (B19 for tags and buses) and reruns every lane's tests. [Core contract](core-v1.md) rules (ownership, failure, determinism) apply unchanged.

## Lanes and ownership

`api.features.Lane` lists the lanes in dispatch order: `functions`, `arrays`, `sugar`, `tags`, `buses`. `api.features.owner(node.data)` names the lane owning a feature node; core nodes have none.

| Lane | Bucket | Owns |
| --- | --- | --- |
| functions | B16 | `function` roots, calls resolving to functions, `return_statement`, `while_statement`, `for_statement` (its initializer may be an `initialization`) |
| arrays | B17 | `array_literal`, plus array forms the core leaves unsupported: unknown indexes, shape-changing variable stores, array template arguments, partial component arrays, smaller-than-target signal stores |
| sugar | B18 | `tuple`, `underscore`, `parallel`, `anonymous_component` (also as a statement), `template.parallel`, and assignments whose target is not a variable access (multiple substitutions) |
| tags | B20 | `declaration.tags`, tag reads and writes through `member` |
| buses | B21 | `bus_definition`, `declaration.bus`, bus field `member` chains |

A node no handler accepts fails as `UnsupportedFeature` with `api.features.unsupported(lane)`, at the first stage that meets it. Owners cannot be inferred for calls and multiple substitutions from the node alone; the lane checks resolution itself.

## AST

`api.Node` declares every pinned v2.2.3 construct except custom gates (`pragma custom_templates`, `custom`, `extern_c`), which stay parser rejections. B07/B08 parse the whole grammar into these variants, so lanes never parse:

- `literal: FieldElement`: a parser-synthesized constant. `x++`/`x--` are `x = x + 1`/`x = x - 1` with a literal one, as `ast_shortcuts::plusplus`/`subsub`.
- `string: Span`: a whole `log` string argument, quotes included.
- `initialization: []const NodeId`: the declarations and assignments one declaration splits into where no block can splice them (`parseStatement`, `for` initializers). No new scope.
- `array_literal`, `tuple` (two or more elements), `underscore`, `parallel: NodeId`, `anonymous_component: { template, arguments, inputs: []ComponentInput }`, `bus_definition`.
- Defaulted fields: `declaration.tags`, `declaration.bus` (the bus type name or call), `template.parallel`.
- `declaration.anonymous` (B19): an anonymous component created inside a loop, as the sugar lowering hoists it (`VariableType::AnonymousComponent`). Its one dimension is the loop's `anon_var_{line}_{offset}` counter, never evaluated; the core declares an empty component array and `Executor.reserveAnonymous` adds the cell each creation `name[counter] = T(...)` addresses, so `.sym` names it `T_{line}_{offset}[k]` as the reference does.
- `assignment.target` is any expression. A tuple declaration `var (a, b) = e` is the declarations followed by one assignment to `tuple(a, b)`, as `split_declaration_into_single_nodes_and_multisubstitution`.

Buses still fail in the parser (`bus B`, `B x`, `input B x`) until B19 freezes their declaration context; their variants are declared now. Sinks copy every variable-length payload, `ComponentInput` lists included (`semantic.copyNode`).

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
| Semantic | `semantic.Handler.node(context, *Analyzer, Visit, NodeId) Failure!?Outcome` | Offered every statement and expression node of every walk before the core. `Visit` names the walk (`shape`, `wires`, `symbols`, `returns`, `infer`, `inference`, `apply_inference`, `types`, `knownness`, `tag`, `unknown_index`, `uses`, `execution`, `constant`) and carries its state; `Outcome` returns that walk's result (`none` for statement walks). Recurse with `Analyzer.visitStatement`/`visitExpression`. A wrong outcome is `malformed_program`. |
| Elaboration | `elaborate.Handler.definition(context, *Executor, NodeId) Failure!bool` | Offered `function` and `bus_definition` roots by `prepare`. |
| Elaboration | `elaborate.Handler.statement(context, *Executor, *Frame, NodeId) Failure!bool` | Offered every statement before the core executes it. A `return` sets `Frame.returned`; `Executor.statements` stops a block while it is set. |
| Elaboration | `elaborate.Handler.expression(context, *Executor, *Frame, NodeId) Failure!?Value` | Offered every expression before the core evaluates it. |
| Witness plan | `Instruction.call`, `Instruction.return`, `Plan.functions`, `witness.Function` | Function code reached by `call`: arguments in the first locals, results flattened row-major, no signal or component access. Handlers append functions to `Executor.functions`; `elaborate` publishes them. B12 validates arity, range, placement and purity; B23 rejects plans it cannot run. |

Host API: the `pub` methods and types of `semantic.Analyzer` (`src/semantic/analysis.zig`: walks, `reject`, `unsupported`, `get`, `canon`, `path`, `designate`, `constant`, scope types) and `elaborate.Executor` (`src/elaborate/execute.zig`: `statement`, `statements`, `eval`, `read`, `assignSignal`, `declare`, `fail`, `unsupported`, `scalar`, `constant`, `Frame`, `Emitter`, `Value`, `cellCount`, `locate`) are the frozen host surface. Handlers may read and mutate walk state through them; they must keep the reference evaluation and declaration order, never reorder signals or rows, and report rejections through the host so codes and spans reach `Report`. Per-compilation lane state lives in `Analyzer.lanes` and `Executor.lanes` (B19), one slot per lane allocated from that stage's `scratch`, never in globals or thread-locals.

## Test adapters

- `circom.compileSourcesWith(allocator, sources, options, clock, report, *const Features)` runs the whole pipeline with any handler set; start from `circom.registered_features` and `set` one lane. Every lane test root imports `circom`.
- `semantic.analyzeWith` and `elaborate.elaborateWith` run one stage with explicit extensions.
- `tests/integration/features.zig` shows a claimed construct (`one()`) through every walk and a lowering (`parallel e` to `e`), each matching the equivalent core program byte for byte.

A completed lane sets `bootstrap_stub = false`, makes `checkSupport` succeed and replaces its fail-closed test with acceptance and rejection fixtures, captured with `tools/reference/capture.sh` on the host reference.
