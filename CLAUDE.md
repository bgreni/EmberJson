# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

All commands use **Pixi** as the task runner.

```bash
pixi run test          # Run all tests
pixi run build         # Build emberjson.mojoc
pixi run format        # Format code (mojo format -l 80 .)
pixi run bench         # Run benchmarks
pixi run fuzz          # Run fuzzing tests
pixi run precommit     # check_lock_compilers + format + test + python_compat + fuzz
```

**Evaluating peformance changes**

Running `pixi run bench_compare` generates a table that compares
the current run to the established values in `bench_result.txt`. Use
this command to evaluate performance related changes you make.

**Run a single test file:**
```bash
pixi run mojo -D ASSERT=all -I . test/emberjson/<path/to/test.mojo>
```

Tests are orchestrated by `run_tests.py`, which walks `test/emberjson/` and runs each `.mojo` file with `mojo -D ASSERT=all -I .`.

## Architecture

**EmberJson** is a JSON parsing/serialization library in Mojo (by Modular).

### Core Type

`Value` in `emberjson/value.mojo` is a `union` (stdlib style: `snake_case`
cases) of the 8 possible JSON types:

```
union Value:
    case int(Int64)
    case uint(UInt64)
    case float(Float64)
    case string(String)
    case bool(Bool)
    case object(Object)
    case array(Array)
    case null()
```

All JSON data is represented as this unified type. Read payloads with
`match` (`case .string(ref s):`); there are no per-type accessors, only
`is_*()` predicates.

### Module Layout

- **`emberjson/__init__.mojo`** — public API: `from_json`, `try_from_json`, `to_json`, `to_json_pretty`, etc.
- **`emberjson/value.mojo`** — core `Value` type
- **`emberjson/array.mojo`**, **`object.mojo`** — collection types
- **`emberjson/_deserialize/`** — parsing pipeline:
  - `parser.mojo` — hand-written recursive descent parser
  - `_scan.mojo` — raw byte scanners (whitespace, plain string runs,
    delimiter-only value skips) shared by the reflection cursor and
    `parse_pointer`; every wide load is gated on the bytes left
  - `query.mojo` — `parse_pointer`, a single pass that parses only the target
  - `slow_float_parse.mojo` — fallback float parsing
  - `tables.mojo` — power-of-ten and power-of-five tables for float parsing
- **`emberjson/_serde/`** — the JSON format layer for
  [emberserde](https://github.com/bgreni/EmberSerde) (pinned in
  `pixi.toml`, published on mojo-forge), which supplies the
  format-agnostic `Serializable`/`Deserializable` framework and reflection
  defaults:
  - `serializer.mojo` — `EmberJsonSerializer` + `to_json`
  - `deserializer.mojo` — `EmberJsonDeserializer` + `from_json`: one pass
    over the caller's unpadded input (`EmberJsonCursor`, glaze style: no
    index, no copy), with the hand-written `Parser` reading numbers and
    raising errors
- **`emberjson/_deserialize/_errors.mojo`** — every parse error message.
  Each engine (`Value`, reflection, the skip validator) detects errors in
  its own walk and raises these shared constructors;
  `test/emberjson/test_error_parity.mojo` checks that they raise the same
  error for the same malformed input. JSON Pointer raises through the same
  constructors; its errors are covered by
  `test/emberjson/parsing/test_parse_pointer.mojo`. A `Lazy` array/object
  capture only counts brackets (simdjson On Demand style), so it is held to
  the same verdict once `.get()` runs, not the same error
- **`emberjson/teju/`** — Teju Jagua float-to-string algorithm (large lookup tables in `tables.mojo`)
- **`emberjson/schema.mojo`** — the `coerce_*` functions for emberserde's
  `Transform`; field validation, clamping and redaction are emberserde
  annotations (`@__annotation(Range(0, 10))`), re-exported from `emberjson`
- **`emberjson/_pointer.mojo`** — RFC 6901 JSON Pointer
- **`emberjson/patch/`** — RFC 6902 JSON Patch
- **`emberjson/lazy.mojo`** — lazy/deferred parsing
- **`emberjson/jsonl.mojo`** — JSON Lines format

### Key Traits

- `JsonValue` — base trait for JSON-compatible types
- emberserde's `Serializable` / `Deserializable` — implement for custom
  serialization/deserialization (re-exported through `emberjson.traits`)

### Public API

```mojo
from_json[T, options](json_string)     # → T (raises DeserializationError)
try_from_json[T, options](json_string) # → Optional[T]
to_json[pretty, indent](value)         # → String (raises SerializationError)
to_json_pretty[indent](value)          # → String, indented

# T selects the strategy at compile time:
#   Value    → hand-written recursive-descent parser, mutable union
#   other    → emberserde reflection, single pass

parse_pointer[options](s, "/a/b/0")    # → Value (only the target is parsed)
try_parse_pointer[options](s, path)    # → Optional[Value]
is_valid_utf8(bytes_or_slice)          # → Bool (ON by default in from_json)
```

A full reference for the Mojo APIs https://docs.modular.com/llms-mojo.txt
