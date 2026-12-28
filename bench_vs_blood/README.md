# EmberJson vs Blood `std.json` vs Glaze: typed decoding

Compares `from_json[T]` with `std.json.decode_bytes<T>` from
[Blood](https://github.com/anomalyco/blood) and `glz::read` from
[Glaze](https://github.com/stephenberry/glaze) (C++). `gen.py` writes every
harness from one schema, so the structs match field for field. Each harness prints a digest
of every decoded value, and `run.py` refuses to report a workload whose digests
differ.

## Running

```bash
python3 bench_vs_blood/gen.py
pixi run mojo build -I . bench_vs_blood/ember.mojo -o /tmp/ember
(cd bench_vs_blood/blood && blood build vsbench.main --release -o /tmp/blood)
clang++ -std=c++23 -O3 -DNDEBUG -march=x86-64-v3 -DSTRICT -I GLAZE_INCLUDE \
    bench_vs_blood/glaze.cpp -o /tmp/glaze
python3 bench_vs_blood/run.py ember=/tmp/ember blood=/tmp/blood glaze=/tmp/glaze
```

`glaze.cpp` takes these defines: `STRICT` turns on the checks the other two
always make, `MIMALLOC` replaces `new`/`delete` (link mimalloc too), and `REUSE`
decodes into one object instead of a fresh one.

`run.py` pins to one core and alternates the binaries each round. Run it on an
idle machine.

## EmberJson vs Blood

Mojo 1.3.0, Blood 0.0.25, Xeon @ 2.10GHz (Sapphire Rapids VM), Linux, each
compiler's default CPU target. 15 rounds. Time is parse plus freeing the
result; speed is EmberJson relative to Blood (above 1 means EmberJson is
faster), with a 95% interval.

| workload | EmberJson us (MB/s) | Blood us (MB/s) | EmberJson speed |
|---|---|---|---|
| twitter | 643 (982) | 426 (1481) | 0.66x [0.64, 0.70] |
| twitter_partial | 294 (2145) | 331 (1908) | 1.12x [1.10, 1.18] |
| citm | 924 (1869) | 795 (2171) | 0.85x [0.83, 0.87] |
| citm_minify | 615 (813) | 566 (883) | 0.92x [0.89, 0.94] |
| canada | 5021 (448) | 3043 (740) | 0.61x [0.59, 0.62] |
| canada_tuple | 2437 (924) | 1882 (1196) | 0.78x [0.75, 0.81] |
| users_1k | 633 (491) | 554 (561) | 0.87x [0.84, 0.87] |
| status_batch | 596 (783) | 280 (1664) | 0.47x [0.45, 0.48] |
| user_batch | 728 (427) | 420 (740) | 0.57x [0.56, 0.59] |
| geomean | | | 0.74x |

- `twitter_partial` keeps a few fields and skips the rest.
- `canada` reads points as `List[Float64]`; `canada_tuple` reads them as
  `Tuple[Float64, Float64]`, which needs a hand-written codec in Blood.
- `status_batch` is 100 documents of about 4.7KB; `user_batch` is 1000 of about
  310B.

Settings that move the numbers (7 rounds):

- Matching the CPU target (both AVX2, or both native) leaves the geomean at
  0.72x-0.75x.
- Blood with `--lto full` is about 6% faster overall (EmberJson at 0.69x).
- `GLIBC_TUNABLES=glibc.pthread.rseq=0` makes EmberJson about 10% faster on
  `canada` and 13% on `user_batch`. On this glibc (2.39) it lets the TCMalloc in
  Mojo's runtime use its per-CPU fast path.

## Blood vs Glaze

Glaze 9.1.0 with Clang 23, both sides built for AVX2, 9 rounds, same machine.
Microseconds for parse plus free. Glaze is built with `STRICT`.

| workload | Blood | Glaze, glibc malloc | Glaze, mimalloc |
|---|---|---|---|
| twitter | 417 | 490 | 400 |
| twitter_partial | 338 | 356 | 352 |
| citm | 763 | 857 | 775 |
| citm_minify | 570 | 490 | 402 |
| canada | 3002 | 4841 | 3492 |
| canada_tuple | 1884 | 2334 | 2304 |
| users_1k | 554 | 882 | 657 |
| status_batch | 278 | 309 | 296 |
| user_batch | 420 | 679 | 653 |
| Blood's speed, geomean | | 1.25x | 1.08x |

- Much of the gap is the allocator. Blood's runtime has its own; C++ uses
  glibc's unless told otherwise. With Blood's cache off
  (`BLOOD_RT_NOCACHE=1`) it is 1.07x the speed of Glaze on glibc.
- LTO on both sides, with mimalloc for Glaze, gives Blood 1.11x.
- Without `STRICT`, Glaze does not fully check skipped values, missing fields or
  trailing content, and takes 239 us on `twitter_partial`.
- `REUSE` puts Glaze ahead overall (Blood at 0.83x), but an optional field absent
  from the new document keeps its old value.
- Preloading conda-forge's mimalloc does nothing: it does not export `malloc`.

## Differences in behaviour

EmberJson and Blood both validate UTF-8 (skipped values included), reject duplicate struct fields,
skip but check unknown keys, and round `f64` correctly. They differ on: duplicate
keys in a map (EmberJson rejects, Blood keeps the last), lone surrogate escapes
(EmberJson rejects, Blood substitutes U+FFFD) and default nesting limit (1024 vs
128). None of these inputs contain such cases.

Glaze with `STRICT` matched Blood on every malformed input tried except two: it
accepts duplicate struct fields and rejects lone surrogates.
