# Every parse engine must reject a malformed input with the same error: the
# same message and `DerErrorKind`, built by the shared constructors in
# `emberjson/_deserialize/_errors.mojo`. The `Value` parser is the reference;
# each case also runs through reflection into a type that matches the
# input's shape, which reads the bytes in a single pass of its own and
# reads scalars inline away from the end of the input;
# as written, padded with leading whitespace, padded with trailing
# whitespace (both past `PAD_INPUT_THRESHOLD`, where `Value` parses a
# padded copy), and as a field (`{"v": ...`), where
# reflection reads it through a struct. (Reflection also prepends the field
# path, which is not compared.) The field is followed by
# `#`, which no token can take in, rather than by `}`, which could complete
# a truncated input into a value the target rejects for its shape (`{` into
# `{}`, a struct missing its fields).
#
# Only malformed JSON is compared, read as the type it is written as: a
# value of another type is a `TypeMismatch` that only reflection raises,
# judged by its first byte (`12x` read as a list is a mismatch).
#
# A `Lazy` capture counts an array's or object's brackets and validates
# nothing inside ("validate what you use"), so it is
# held to `Value`'s verdict, not its error: captured as the root or as a
# field and then read with `get()`, every malformed input is rejected.

from std.testing import assert_equal, assert_false, assert_true, TestSuite
from std.collections import Dict
from std.utils import Variant
from emberjson import from_json, Value, ParseOptions
from emberjson.lazy import LazyValue
from emberjson.utils import PAD_INPUT_THRESHOLD
from emberserde.utils import Base


@fieldwise_init
struct Wrap[T: Base](Defaultable, Movable):
    # `Optional` makes the struct `Defaultable`, which a struct with fields
    # that need destructors must be, whatever `T` is.
    var v: Optional[Self.T]

    def __init__(out self):
        self.v = None


@fieldwise_init
struct WrapLazy[o: ImmOrigin](Movable):
    var v: LazyValue[Self.o]


@fieldwise_init
struct Pair(Movable):
    var a: Int64
    var b: Int64


def _outcome[
    T: Movable & Deinitable, options: ParseOptions
](json: String) -> String:
    """How `from_json[T]` ends on `json`: "<kind>: <message>" or
    "accepted"."""
    try:
        _ = from_json[T, options](StringSpan(json))
    except e:
        return String(e.kind, ": ", e.message)
    return "accepted"


def _same[
    T: Movable & Deinitable, options: ParseOptions
](json: String, want: String, engine: StaticString) raises:
    assert_equal(
        _outcome[T, options](json),
        want,
        String(engine, " differs from Value on: ", repr(json)),
    )


def _lazy_read[options: ParseOptions](json: String, field: Bool) raises:
    """Captures `json` in a `Lazy` (the root, or `WrapLazy`'s field) and
    reads it with `get()`."""
    if field:
        _ = from_json[WrapLazy[ImmAnyOrigin], options](StringSpan(json)).v.get()
    else:
        _ = from_json[LazyValue[ImmAnyOrigin], options](StringSpan(json)).get()


def _lazy_accepts[options: ParseOptions](json: String, field: Bool) -> Bool:
    try:
        _lazy_read[options](json, field)
    except:
        return False
    return True


def _check[
    T: Base, options: ParseOptions = ParseOptions()
](json: String) raises:
    """`json` is malformed, and every engine rejects it as `Value` does
    (`Lazy` in verdict only)."""
    var pad = String()
    for _ in range(PAD_INPUT_THRESHOLD + 8):
        pad += " "
    for input in [json, pad + json, json + pad]:
        var want = _outcome[Value, options](input)
        assert_true(want != "accepted", String("Value accepts: ", repr(input)))
        assert_false(
            _lazy_accepts[options](input, False),
            String("Lazy accepts: ", repr(input)),
        )
        _same[T, options](input, want, "reflection")

        var field = String('{"v": ', input, "#")
        want = _outcome[Value, options](field)
        assert_true(want != "accepted", String("Value accepts: ", repr(field)))
        _same[Wrap[T], options](field, want, "reflection")
        assert_false(
            _lazy_accepts[options](field, True),
            String("Lazy field accepts: ", repr(field)),
        )


def test_empty() raises:
    _check[List[Int64]]("")
    _check[List[Int64]]("   ")
    _check[String]("")
    _check[Pair]("\n")


def test_arrays() raises:
    comptime L = List[Int64]
    _check[L]("[")
    _check[L]("[1")
    _check[L]("[1,")
    _check[L]("[1, 2")
    _check[L]("[1 2]")
    _check[L]("[1,]")
    _check[L]("[1,,2]")
    _check[L]("[,1]")
    _check[L]("[1:2]")
    _check[L]("[1}")
    _check[L]("]")
    _check[L]("[x]")
    _check[L]("[1]]")
    _check[L]("[1] x")
    _check[L]("[1] [2]")


def test_nested_arrays() raises:
    comptime LL = List[List[Int64]]
    _check[LL]("[[1],[2]")
    _check[LL]("[[1] [2]]")
    _check[LL]("[[1],]")
    _check[LL]("[[1,]]")
    _check[LL]("[[1}]")
    _check[LL]("[[1]}")
    _check[LL]("[[")


def test_numbers() raises:
    comptime L = List[Int64]
    _check[L]("[1x]")
    _check[L]("[1;2]")
    _check[L]("[01]")
    _check[L]("[1.]")
    _check[L]("[1.x]")
    _check[L]("[-]")
    _check[L]("[--1]")
    _check[L]("[+1]")
    _check[L]("[1e]")
    _check[L]("[1e+]")
    _check[Int64]("12x")
    _check[Int64]("-")
    _check[Int64]("1 2")

    comptime F = List[Float64]
    _check[F]("[1.5x]")
    _check[F]("[1.5e+-3]")
    _check[F]("[1e999]")
    _check[F]("[-1e999]")
    _check[F]("[.5]")
    _check[F]("[1.5")
    _check[F]("[1.5,]")
    _check[Float64]("1.5 2")
    _check[Float64]("1.5e")
    _check[Float64]("1.5x")
    _check[Float64]("1e5x")
    _check[Float32]("1.5x")


def test_literals() raises:
    comptime B = List[Bool]
    _check[B]("[t")
    _check[B]("[tru]")
    _check[B]("[truex]")
    _check[B]("[fals]")
    _check[B]("[falsey]")
    _check[B]("[true false]")
    _check[B]("[True]")
    _check[Bool]("truex")
    _check[Bool]("true false")

    comptime O = List[Optional[Int64]]
    _check[O]("[n")
    _check[O]("[nul]")
    _check[O]("[nullx]")
    _check[O]("[null null]")
    _check[Optional[Int64]]("nulll")


def test_misspelled_literal_for_other_type() raises:
    # A misspelled `true`/`false`/`null` or a `+` is malformed JSON whatever
    # was expected there.
    _check[List[Int64]]("[nul]")
    _check[List[Int64]]("[tru")
    _check[List[Int64]]("[+]")
    _check[String]("tru")
    _check[String]("nul")
    _check[Pair]("fals")
    _check[List[Bool]]("[nulx]")


def test_strings() raises:
    comptime S = List[String]
    _check[S]('["abc')
    _check[S]('["a\\qb"]')
    _check[S]('["a\\qb')
    _check[S]('["a\x01"]')
    _check[S]('["a\x01')
    _check[S]('["a\x1f\\q"]')
    _check[S]('["a\\q\x1f"]')
    _check[S]('["\\u12"]')
    _check[S]('["\\u12G4"]')
    _check[S]('["\\uD800"]')
    _check[S]('["\\uD800\\u0041"]')
    _check[S]('["a" "b"]')
    _check[S]('["a"x]')
    _check[S]('["a\\')
    _check[S]('["a",]')
    _check[String]('"abc')
    _check[String]('"abc"x')
    _check[String]('"a" "b"')
    _check[String]('"0123456789abcdef0123456789\x01"')
    _check[String]('"0123456789abcdef0123456789\\x"')


def test_structs() raises:
    _check[Pair]("{")
    _check[Pair]('{"a"')
    _check[Pair]('{"a":')
    _check[Pair]('{"a":1,')
    _check[Pair]('{"a":1,"b"')
    _check[Pair]('{"a":1,"b":2')
    _check[Pair]('{"a":1 "b":2}')
    _check[Pair]('{"a":1,}')
    _check[Pair]('{"a":1,"b":2,}')
    _check[Pair]('{"a" 1}')
    _check[Pair]('{"a":}')
    _check[Pair]("{a:1}")
    _check[Pair]('{"a":1,,"b":2}')
    _check[Pair]('{"a":1;"b":2}')
    _check[Pair]('{"a":1x}')
    _check[Pair]('{"a":1,"b":2 x}')
    _check[Pair]('{"a":1, "b":2]')
    _check[Pair]('{"a":1,"b":2}}')
    _check[Pair]('{"a":1,"b":2} {')


def test_struct_keys() raises:
    # A malformed key is judged before the colon after it (a scanner that
    # only paired quotes would take `\:` for an escape and run on).
    _check[Pair]('{"a\\:1}')
    _check[Pair]('{"a\\:1, "b": 2}')
    _check[Pair]('{"a\\u12G4": 1}')
    _check[Pair]('{"\\u12G4" 1}')
    _check[Pair]('{"a\x01":1}')
    _check[Pair]('{"a\x01" 1}')
    _check[Pair]('{"a\\q" 1}')


def test_struct_reordered() raises:
    # Keys out of declaration order.
    _check[Pair]('{"b":1 "a":2}')
    _check[Pair]('{"b":1,}')
    _check[Pair]('{"b":1,"a":2')
    _check[Pair]('{"b":1,"a"2}')


def test_control_bytes_at_every_position() raises:
    # Every control byte, 0x1F included, wherever the string scan meets it:
    # in its first word, in a 16-byte chunk, in the tail. Read as a map's
    # value, and skipped as a field `Wrap` does not have.
    comptime D = ParseOptions()
    for c in [0x00, 0x01, 0x08, 0x09, 0x0A, 0x0D, 0x1E, 0x1F]:
        for n in range(41):
            for i in range(n + 1):
                var s = String('{"k":"', "x" * i, chr(c), "x" * (n - i), '"}')
                var want = _outcome[Value, D](s)
                assert_true("Control characters must be escaped" in want)
                _same[Dict[String, String], D](s, want, "reflection")
                _same[Wrap[Int64], D](s, want, "the skip")
    # 0x20 and 0x7F are not control bytes.
    var plain = '[" a\x7fbcdefghijklmnopqrstuvwxyz"]'
    assert_equal(_outcome[List[String], D](plain), "accepted")


def test_skipped_fields() raises:
    # An unknown field's value goes through `EmberJsonCursor.skip_value`.
    _check[Pair]('{"a":1,"z":[1 2],"b":2}')
    _check[Pair]('{"a":1,"z":[1,],"b":2}')
    _check[Pair]('{"a":1,"z":{"q" 1},"b":2}')
    _check[Pair]('{"a":1,"z":{"q":1,},"b":2}')
    _check[Pair]('{"a":1,"z":{q:1},"b":2}')
    _check[Pair]('{"a":1,"z":tru,"b":2}')
    _check[Pair]('{"a":1,"z":"ab\\q","b":2}')
    _check[Pair]('{"a":1,"z":1x,"b":2}')
    _check[Pair]('{"a":1,"z":1.e5,"b":2}')
    _check[Pair]('{"a":1,"z":+1,"b":2}')
    _check[Pair]('{"a":1,"z":[1')


def test_maps() raises:
    comptime M = Dict[String, Int64]
    _check[M]("{")
    _check[M]('{"a"')
    _check[M]('{"a":1')
    _check[M]('{"a":1,')
    _check[M]('{"a" 1}')
    _check[M]('{"a":1 "b":2}')
    _check[M]('{"a":1,}')
    _check[M]('{"a":1,,"b":2}')
    _check[M]("{1:2}")
    _check[M]('{"a":1,2:3}')
    _check[M]('{"a\x01":1}')
    _check[M]('{"a\\q":1}')
    _check[M]('{"a":1,"a":2}')
    _check[M]('{"\\u0061":1,"a":2}')


def test_tuples() raises:
    comptime T = Tuple[Int64, Int64]
    _check[T]("[1 2]")
    _check[T]("[1,")
    _check[T]("[1,2")
    _check[T]("[1,2 3]")
    _check[T]("[1,2,]")
    _check[T]("[1,2}")


def test_enums() raises:
    comptime E = Variant[Bool, String]
    _check[E]("{")
    _check[E]('{"Bool"')
    _check[E]('{"Bool" true}')
    _check[E]('{"Bool":true')
    _check[E]('{"Bool":true,}')
    _check[E]('{"Bool":true x}')
    _check[E]('{"Bool":tru}')
    _check[E]("{1:true}")
    _check[E]('{"Bo\\ql":true}')
    _check[E]('{"Bool":true,')
    _check[E]('{"Bool":true,#')
    _check[E]('{"Bool":true,"b')
    _check[E]('{"Bool":true,"b" 1}')
    _check[E]('{"Bool":true,"b":}')


enum Ink:
    case none
    case red


union Paint(Writable):
    case none()
    case rgb(Int64, Int64)


def test_enum_and_union_declarations() raises:
    _check[Ink]('"no')
    _check[Ink]('"none')
    _check[Ink]('"none" x')
    _check[Ink]('"no\\qne"')
    _check[Ink]("nul")
    _check[Paint]("{")
    _check[Paint]('{"none"')
    _check[Paint]('{"none" []}')
    _check[Paint]('{"none":nul}')
    _check[Paint]('{"none":[')
    _check[Paint]('{"none":[x]}')
    _check[Paint]('{"none":[}')
    _check[Paint]('{"none":[]')
    _check[Paint]('{"none":[],}')
    _check[Paint]('{"none":[] x}')
    _check[Paint]('{"rgb":[1,2}')
    _check[Paint]('{"rgb":[1,2]')
    _check[Paint]('{"rgb":[1,2,]}')
    _check[Paint]('{"rgb":[1,2,x]}')
    _check[Paint]("{1:[]}")
    _check[Paint]('{"nope" 1}')
    _check[Paint]('{"no\\u0070e" 1}')
    _check[Paint]('{"none":[],"b":x}')


comptime _INTERESTING: StaticString = ',:"\\ 0-.e}]{[xnt\x01'


def _mutations(s: String) -> List[String]:
    """Every truncation, and every single-byte deletion, replacement and
    insertion (from a set of JSON-significant bytes) of `s`."""
    var out = List[String]()
    var b = s.as_bytes()
    var extra = _INTERESTING.as_bytes()
    for i in range(len(b) + 1):
        out.append(String(StringSpan(unsafe_from_utf8=b[:i])))
    for i in range(len(b)):
        var d = List[Byte](b[:i])
        d.extend(b[i + 1 :])
        out.append(String(unsafe_from_utf8=d^))
        for k in range(len(extra)):
            var r = List[Byte](b)
            r[i] = extra[k]
            out.append(String(unsafe_from_utf8=r^))
            var ins = List[Byte](b[:i])
            ins.append(extra[k])
            ins.extend(b[i:])
            out.append(String(unsafe_from_utf8=ins^))
    return out^


def test_mutations_across_parsers() raises:
    # The parsers that read any JSON agree on every mutation of these
    # documents, accepted or not: a `Lazy` capture and its `get()` in
    # verdict (see the top of the file).
    var docs: List[String] = [
        '{"a":[1,-2.5e3,true,null],"b":{"c":"x\\n\\u00e9"},"d":[]}',
        '[{"k":"\\uD834\\uDD1E"},[0.5,[false]],"",{}]',
    ]
    var pad = String()
    for _ in range(PAD_INPUT_THRESHOLD + 8):
        pad += " "
    var cases = 0
    for doc in docs:
        for m in _mutations(doc):
            for input in [m, pad + m, m + pad]:
                var want = _outcome[Value, ParseOptions()](input)
                assert_equal(
                    _lazy_accepts[ParseOptions()](input, False),
                    want == "accepted",
                    String("Lazy differs from Value on: ", repr(input)),
                )
                cases += 1
    assert_true(cases > 1000)


@fieldwise_init
struct Skipper(Defaultable, Movable):
    var a: Optional[Int64]

    def __init__(out self):
        self.a = None


def test_mutations_through_skipped_field() raises:
    # Reflection skips an unknown field's value with its own validating
    # walk; it agrees with `Value` on every mutation of these documents
    # written as that value, accepted or not, except for the limits a skip
    # does not check. Padded as well, so the skip also ends far from the
    # end of the input.
    var docs: List[String] = [
        '{"a":[1,-2.5e3,true,null],"b":{"c":"x\\n\\u00e9"},"d":[]}',
        '[{"k":"\\uD834\\uDD1E"},[0.5,[false]],"",{}]',
    ]
    var pad = String()
    for _ in range(1100):
        pad += " "
    var cases = 0
    for doc in docs:
        for m in _mutations(doc):
            for input in [
                String('{"z":', m, "}"),
                String('{"z":', m, ',"a":1}'),
                String('{"z":', m, pad, "}"),
            ]:
                var want = _outcome[Value, ParseOptions()](input)
                if not (
                    want.startswith("DuplicateField")
                    or want.endswith("Infinite float")
                ):
                    _same[Skipper, ParseOptions()](input, want, "skip")
                cases += 1
    assert_true(cases > 1000)


def _kind[T: Movable & Deinitable](json: String) -> String:
    try:
        _ = from_json[T](StringSpan(json))
    except e:
        return String(e.kind)
    return "accepted"


def test_wrong_shapes_are_mismatches() raises:
    # Well-formed JSON the target cannot hold is not compared above: `Value`
    # accepts it, and reflection raises a `TypeMismatch`, never the
    # `InvalidValue` of malformed JSON.
    comptime T = Tuple[Int64, Int64]
    for json in ["[]", "[1]", "[1,2,3]", "{}", "1", '"a"']:
        assert_equal(_kind[T](json), "TypeMismatch", json)
    comptime E = Variant[Bool, String]
    for json in ["{}", '{"Bool":true,"x":1}', "[]", "true"]:
        assert_equal(_kind[E](json), "TypeMismatch", json)
    for json in ["[]", "1", "true", "null"]:
        assert_equal(_kind[Pair](json), "TypeMismatch", json)
        assert_equal(_kind[String](json), "TypeMismatch", json)


def test_depth() raises:
    comptime opts = ParseOptions(max_depth=2)
    _check[List[List[List[Int64]]], opts]("[[[1]]]")
    _check[Pair, opts]('{"a":1,"z":[[1]],"b":2}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
