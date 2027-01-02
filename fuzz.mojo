from emberjson import (
    from_json,
    to_json,
    Array,
    Object,
    Value,
    Null,
    LazyValue,
    is_valid_utf8,
)
from emberjson._utf8 import _is_valid_utf8_scalar
from std.testing import assert_equal
from std.testing.prop.strategy import Strategy, Rng
from std.testing.prop.strategy.string_strategy import _StringStrategy
from std.testing.prop import PropTest, PropTestConfig
from std.benchmark import keep
from std.time import perf_counter_ns
from std.sys import is_defined
from std.testing import assert_equal


@fieldwise_init
struct JsonStringStrategy(Movable, Strategy):
    comptime Value = String

    def value(self, mut rng: Rng) raises -> Self.Value:
        var j: Value

        if coin_flip(rng):
            j = self.gen_object(rng, 0)
        else:
            j = self.gen_array(rng, 0)

        return String(j)

    def gen_value(self, mut rng: Rng, depth: Int) raises -> Value:
        var max_choice = 7  # 0-7
        if depth > 5:
            max_choice = 5  # 0-5 (Scalars: Null, Int, UInt, Str, Bool, Float)

        var a = rng.rand_int(min=0, max=max_choice)

        if a == 0:
            return Null()
        elif a == 1:
            return rng.rand_scalar[DType.int64]()
        elif a == 2:
            return rng.rand_scalar[DType.uint64]()
        elif a == 3:
            return self.gen_string(rng)
        elif a == 4:
            return coin_flip(rng)
        elif a == 5:
            return rng.rand_scalar[DType.float64]()
        elif a == 6:
            return self.gen_array(rng, depth + 1)
        elif a == 7:
            return self.gen_object(rng, depth + 1)
        else:
            raise Error("Invalid choice")

    def gen_string(self, mut rng: Rng) raises -> String:
        # The stdlib string strategy.
        var strat = _StringStrategy(
            min_len=0, max_len=20, unicode=False, only_printable=True
        )
        return strat.value(rng)

    def gen_array(self, mut rng: Rng, depth: Int) raises -> Array:
        var arr = Array()
        var l = rng.rand_int(min=0, max=20 // max(depth, 1))
        arr.reserve(l)
        for _ in range(l):
            arr.append(self.gen_value(rng, depth))
        return arr^

    def gen_object(self, mut rng: Rng, depth: Int) raises -> Object:
        var ob = Object()
        var l = rng.rand_int(min=0, max=20 // max(depth, 1))
        for _ in range(l):
            ob[self.gen_string(rng)] = self.gen_value(rng, depth)
        return ob^


def coin_flip(mut rng: Rng) raises -> Bool:
    return rng.rand_bool()


@fieldwise_init
struct _SkipsAll(Defaultable, Movable):
    """Binds no key, so every member's value goes through reflection's
    validating skip."""

    var unused_: Optional[Int]

    def __init__(out self):
        self.unused_ = None


def _outcome[T: Movable & Deinitable](s: StringSpan) -> String:
    """How `from_json[T]` ends on `s`: "accepted", or the error."""
    try:
        _ = from_json[T](s)
    except e:
        return String(e.kind, ": ", e.message)
    return "accepted"


def check_engines_agree(s: StringSpan) raises:
    """Differential oracle for the single-pass reflection cursor.

    It must return the `Value` parser's accept/reject verdict on any input,
    both ways it takes in a value it does not read:

    - captured in a `Lazy` and read back with `get()` (a capture only
      counts brackets, so the two together are what validates), which on
      accept must also serialize identically;
    - skipped as the value of an unknown field. A skip checks neither
      duplicate keys nor a float's range, so those two rejections are not
      held against it.
    """
    var want = String()
    var ok = True
    try:
        want = to_json(from_json[Value](s))
    except:
        ok = False

    var lazy_out = String()
    var lazy_ok = True
    try:
        lazy_out = to_json(from_json[LazyValue[ImmAnyOrigin]](s).get())
    except:
        lazy_ok = False
    assert_equal(lazy_ok, ok)
    assert_equal(lazy_out, want)

    var field = List[Byte]('{"z":'.as_bytes())
    field.extend(s.as_bytes())
    field.extend("}".as_bytes())
    var wrapped = StringSpan(unsafe_from_utf8=Span(field))
    var as_value = _outcome[Value](wrapped)
    if not (
        as_value.startswith("DuplicateField")
        or as_value.endswith("Infinite float")
    ):
        assert_equal(
            _outcome[_SkipsAll](wrapped) == "accepted", as_value == "accepted"
        )


def _mutate(s: StringSpan, mut rng: Rng) raises -> List[Byte]:
    """Byte-level corruption of `s`.

    Slicing a valid document (the other corruption mode) can only ever
    produce a PREFIX/SUFFIX of valid bytes, so it never reaches the
    validators that reject bad escapes, raw control characters, or
    malformed UTF-8. This injects bytes drawn from exactly those
    classes.
    """
    var out = List[Byte]()
    for b in s.as_bytes():
        out.append(b)
    if len(out) == 0:
        return out^
    # Known-nasty bytes: raw control chars, a lone backslash, and the
    # lead bytes of overlong / surrogate / 5-byte UTF-8 sequences.
    var nasty = List[Byte]()
    nasty.append(0x00)
    nasty.append(0x09)
    nasty.append(0x1F)
    nasty.append(0x5C)
    nasty.append(0x22)
    nasty.append(0xC0)
    nasty.append(0x80)
    nasty.append(0xED)
    nasty.append(0xA0)
    nasty.append(0xF8)
    nasty.append(0xFF)
    var edits = rng.rand_int(min=1, max=4)
    for _ in range(edits):
        var at = rng.rand_int(min=0, max=len(out) - 1)
        var pick = rng.rand_int(min=0, max=len(nasty) - 1)
        out[at] = nasty[pick]
    return out^


# Must be a top-level (non-capturing) function: `PropTest.test` takes a thin
# `def(var StrategyType.Value) raises` parameter.
def test_parse(var s: String) raises:
    var rng = Rng(seed=Int(perf_counter_ns()))
    var j: Value = {}
    if rng.rand_int(min=0, max=3) == 0:
        var start = rng.rand_int(min=0, max=s.byte_length())
        var end = rng.rand_int(min=start, max=s.byte_length())
        var corrupted = s[byte=start:end]
        try:
            j = from_json[Value](corrupted)
        except:
            # Main thing is we don't want this to crash.
            # But don't enforce failure on the off chance this slicing happens to
            # produce valid json.
            pass
        # The engines must agree even on garbage.
        check_engines_agree(corrupted)
        # Byte-mutated variants reach the escape / control-char /
        # UTF-8 validators that slicing alone cannot.
        var mutated = _mutate(s, rng)
        check_engines_agree(StringSpan(unsafe_from_utf8=Span(mutated)))
        assert_equal(
            is_valid_utf8(Span(mutated)),
            _is_valid_utf8_scalar(mutated.unsafe_ptr(), len(mutated)),
        )
    else:
        j = from_json[Value](s)
        assert_equal(String(j), s)
        check_engines_agree(s)
    keep(j)


def _run_fuzz_tests() raises:
    var iters = 100
    print("Running fuzzy tests...")
    var test = PropTest(config=PropTestConfig(runs=iters))
    test.test(JsonStringStrategy(), test_parse)
    print("Test passed!")


def main() raises:
    comptime if is_defined["GEN_JSONL"]():
        var rng = Rng(seed=Int(perf_counter_ns()))
        var strat = JsonStringStrategy()

        with open("./bench_data/big_lines_complex.jsonl", "w") as f:
            for _ in range(1_000):
                f.write(strat.value(rng), "\n")

    else:
        _run_fuzz_tests()
