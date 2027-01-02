# Every corpus fixture -- the jsonchecker pass/fail files, the roundtrip
# files and the benchmark documents -- through the paths of the reflection
# cursor that take in a value without reading it. Each must agree with the
# `Value` parser: the same accept/reject verdict and, on accept, the same
# serialization.
#
#   - A root `Lazy` capture read back with `get()`. A container's capture
#     only counts brackets, so the two together are what validates.
#   - When the root is an array, `List[LazyValue]`: the cursor walks the
#     elements and captures each.
#   - When the root is an object, `Dict[String, LazyValue]` (the cursor
#     reads the keys, with its own duplicate check, and captures each
#     value), and a struct that binds no key, so every value goes through
#     the validating skip. A skip checks neither duplicate keys nor a
#     float's range, so those two rejections are not held against it, and
#     it yields nothing to serialize.

from std.testing import assert_equal, assert_true, TestSuite
from std.collections import Dict
from std.os import listdir
from emberjson import from_json, to_json, Value
from emberjson.lazy import LazyValue


@fieldwise_init
struct SkipsAll(Defaultable, Movable):
    var unused_: Optional[Int]

    def __init__(out self):
        self.unused_ = None


def _serialized[T: Movable & Deinitable](data: String) -> Optional[String]:
    """`data` parsed as `T` and written back, or `None` when either step
    rejects it (writing a `Lazy` is where its `get()` runs)."""
    try:
        return to_json(from_json[T](data))
    except:
        return None


def _agrees(data: String, name: String) raises -> Bool:
    """Checks `data` against `Value`; whether it was accepted."""
    var want = _serialized[Value](data)
    var why = String()
    if not want:
        try:
            _ = from_json[Value](data)
        except e:
            why = String(e.kind, ": ", e.message)

    comptime L = LazyValue[ImmAnyOrigin]
    assert_equal(_serialized[L](data), want, name + " (Lazy)")

    var root = String(data.strip())
    if root.startswith("["):
        assert_equal(_serialized[List[L]](data), want, name + " (List[Lazy])")
    elif root.startswith("{"):
        assert_equal(
            _serialized[Dict[String, L]](data), want, name + " (Dict of Lazy)"
        )
        if not (
            why.startswith("DuplicateField") or why.endswith("Infinite float")
        ):
            var skipped = True
            try:
                _ = from_json[SkipsAll](data)
            except:
                skipped = False
            assert_equal(skipped, Bool(want), name + " (skip)")
    return Bool(want)


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def test_jsonchecker_fixtures() raises:
    var accepted = 0
    var rejected = 0
    for f in listdir("bench_data/data/jsonchecker"):
        if not f.endswith(".json"):
            continue
        if _agrees(_read("bench_data/data/jsonchecker/" + f), f):
            accepted += 1
        else:
            rejected += 1
    # Both verdicts are exercised.
    assert_true(accepted >= 3)
    assert_true(rejected >= 25)


def test_roundtrip_fixtures() raises:
    var checked = 0
    for f in listdir("bench_data/data/roundtrip"):
        if not f.endswith(".json"):
            continue
        assert_true(_agrees(_read("bench_data/data/roundtrip/" + f), f), f)
        checked += 1
    assert_true(checked >= 25)


def test_bench_documents() raises:
    var files: List[String] = [
        "bench_data/data/twitter.json",
        "bench_data/data/citm_catalog.json",
        "bench_data/data/citm_catalog_minify.json",
        "bench_data/data/canada.json",
        "bench_data/users_1k.json",
    ]
    for path in files:
        assert_true(_agrees(_read(path), path), path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
