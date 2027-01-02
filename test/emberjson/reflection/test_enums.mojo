"""Mojo `enum` and `union` types, read and written as serde's externally
tagged enums."""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_raises, assert_true, TestSuite
from std.utils import Variant

from emberjson import (
    DerErrorKind,
    DeserializationError,
    Lazy,
    ParseOptions,
    RenameAll,
    StrictOptions,
    Value,
    from_json,
    to_json,
    to_json_pretty,
)
from emberserde import (
    Deserializable,
    Deserializer,
    Serializable,
    Serializer,
)
from emberserde.deserialize import RawKind
from emberserde.error import SerializationError


@__annotation(RenameAll(.KebabCase))
enum Color(Equatable, Hashable, Writable):
    case red
    case dark_blue
    case a_name_longer_than_any_inline_string


enum Quoted(Equatable):
    case plain
    case `a"b`


# A payload type without a default.
@fieldwise_init
struct Pin(Copyable, Writable):
    var n: Int


union Shape(Copyable, Writable):
    case empty()
    case circle(Float64)
    case rect(Int, String)
    case pins(Pin, Pin)
    case tint(Color)
    case any(Value)


def _error[
    T: Movable & Deinitable, options: ParseOptions = ParseOptions()
](json: String) -> String:
    try:
        _ = from_json[T, options](json)
    except e:
        return String(e)
    return "accepted"


def _round_trips(shape: Shape, json: String) raises:
    assert_equal(to_json(shape), json)
    assert_equal(String(from_json[Shape](json)), String(shape))
    assert_equal(String(from_json[Shape](to_json_pretty(shape))), String(shape))


def test_enum() raises:
    assert_equal(to_json(Color.dark_blue), '"dark-blue"')
    assert_true(from_json[Color]('"dark-blue"') == .dark_blue)
    # The name alone, and never a union's form.
    for json in ['{"red":[]}', '{"red":null}', "5"]:
        assert_equal(
            _error[Color](json),
            String(
                "Expected an enum case, received: '",
                json[byte=0:1],
                "' (TypeMismatch)",
            ),
        )
    var long = Color.a_name_longer_than_any_inline_string
    assert_true(from_json[Color](to_json(long)) == long)


def test_union() raises:
    _round_trips(.empty(), '{"empty":[]}')
    _round_trips(.circle(1.5), '{"circle":1.5}')
    _round_trips(.rect(3, "x"), '{"rect":[3,"x"]}')
    _round_trips(.pins(Pin(1), Pin(2)), '{"pins":[{"n":1},{"n":2}]}')
    _round_trips(.tint(.red), '{"tint":"red"}')
    _round_trips(.any(from_json[Value]("[1,{}]")), '{"any":[1,{}]}')


# No case has a payload, and still this is a union.
union Signal(Writable):
    case start()
    case stop()


def test_union_of_empty_cases() raises:
    assert_equal(to_json(Signal.stop()), '{"stop":[]}')
    assert_equal(String(from_json[Signal]('{"stop":[]}')), "Signal.stop()")
    assert_equal(String(from_json[Signal]('{"start":[]}')), "Signal.start()")
    assert_equal(
        _error[Signal]('"stop"'),
        "Expected an object, received: '\"' (TypeMismatch)",
    )


def test_pretty() raises:
    assert_equal(to_json_pretty(Color.red), '"red"')
    assert_equal(
        to_json_pretty([Shape.circle(1.5), Shape.rect(3, "x")]),
        """[
    {
        "circle": 1.5
    },
    {
        "rect": [
            3,
            "x"
        ]
    }
]""",
    )


def test_escaped_tags() raises:
    assert_true(from_json[Color]('"\\u0072ed"') == .red)
    assert_true(from_json[Color]('"re\\u0064"') == .red)
    comptime RAW = ParseOptions(ignore_unicode=True)
    assert_true(from_json[Color, RAW]('"red"') == .red)
    assert_equal(
        String(from_json[Shape]('{"circl\\u0065":1.5}')), "Shape.circle(1.5)"
    )
    # A case name that has to be escaped.
    assert_equal(to_json(Quoted.`a"b`), '"a\\"b"')
    assert_true(from_json[Quoted]('"a\\"b"') == .`a"b`)


def test_unknown_case() raises:
    assert_equal(
        _error[Color]('"blue"'), "unknown variant: blue (UnknownVariant)"
    )
    # The declared name is not the wire name.
    assert_equal(
        _error[Color]('"dark_blue"'),
        "unknown variant: dark_blue (UnknownVariant)",
    )
    assert_equal(
        _error[Shape]('{"square":1}'),
        "unknown variant: square (UnknownVariant)",
    )
    assert_equal(
        _error[Canvas]('{"shapes":[{"empty":[]},{"square":1}]}'),
        "at .shapes[1]: unknown variant: square (UnknownVariant)",
    )
    assert_equal(
        _error[Canvas]('{"color":"blue"}'),
        "at .color: unknown variant: blue (UnknownVariant)",
    )


def test_wrong_shapes() raises:
    for json, message in [
        ('"circle"', "Expected an object, received: '\"'"),
        ('{"circle":null}', "Expected a number, received: 'n'"),
        ('"empty"', "Expected an object, received: '\"'"),
        ('{"empty":1}', "Expected an array, received: '1'"),
        ('{"empty":null}', "Expected an array, received: 'n'"),
        ('{"rect":3}', "Expected an array, received: '3'"),
        ("{}", "Expected an enum tag string, received: '}'"),
        ("5", "Expected an object, received: '5'"),
        (
            '{"circle":1.5,"empty":[]}',
            "Expected an object with a single key (an enum tag)",
        ),
    ]:
        assert_equal(_error[Shape](json), String(message, " (TypeMismatch)"))
    for json in ['{"rect":[]}', '{"rect":[3]}', '{"rect":[3,"x",4]}']:
        assert_true("Expected an array of 2 elements" in _error[Shape](json))


struct Canvas(Defaultable, Movable, Writable):
    var color: Color
    var shapes: List[Shape]
    var raw: Value
    var by_color: Dict[Color, Int]
    var last: Optional[Color]

    def __init__(out self):
        self.color = .red
        self.shapes = []
        self.raw = Value(0)
        self.by_color = {}
        self.last = None


def test_fields() raises:
    # In declaration order (the ordered-field path), and out of it.
    var ordered = String(
        '{"color":"dark-blue","shapes":[{"empty":[]},{"circle":2.0}],'
        '"raw":{"empty":null},"by_color":{"red":1,"dark-blue":2},'
        '"last":"red"}'
    )
    var canvas = from_json[Canvas](ordered)
    assert_equal(to_json(canvas), ordered)
    var shuffled = (
        '{"last":"red","by_color":{"red":1,"dark-blue":2},'
        '"raw":{"empty":null},"shapes":[{"empty":[]},{"circle":2}],"other":"red",'
        '"color":"dark-blue"}'
    )
    assert_equal(to_json(from_json[Canvas](shuffled)), ordered)
    assert_equal(to_json(from_json[Canvas](to_json_pretty(canvas))), ordered)


struct Deferred[origin: ImmOrigin](Movable):
    var before: Color
    var shape: Lazy[Shape, Self.origin, RawKind.Any]
    var after: Color


def test_lazy() raises:
    var json = String('{"before":"red","shape":{"rect":[3,"x"]},"after":"red"}')
    var d = from_json[Deferred[origin_of(json)]](json)
    assert_equal(String(d.shape.get()), "Shape.rect(3, x)")
    assert_true(d.after == .red)
    assert_equal(to_json(d), json)


enum Grade(Deserializable, Equatable, Hashable):
    case low
    case high

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        return .high if d.expect_string().startswith("hi") else .low


def test_map_keys() raises:
    assert_equal(
        _error[Dict[Color, Int]]('{"red":1,"dark-blue":2,"\\u0072ed":3}'),
        "at [2]: Duplicate key: red (DuplicateField)",
    )
    comptime DUP = ParseOptions(strict_mode=StrictOptions.ALLOW_DUPLICATE_KEYS)
    var m = from_json[Dict[Color, Int], DUP]('{"red":1,"red":3}')
    assert_equal(m[Color.red], 3)
    assert_true("InvalidValue" in _error[Dict[Color, Int]]("{red:1}"))
    # Two spellings of one case are one key.
    assert_equal(
        _error[Dict[Grade, Int]]('{"low":1,"high":2,"hi":3}'),
        "at [2]: Duplicate key: high (DuplicateField)",
    )


def test_malformed() raises:
    # Every truncation, and every byte dropped or replaced: nothing `Value`
    # rejects is accepted.
    for doc in [
        (
            '{"color":"dark-blue","shapes":[{"empty":[]},{"rect":[3,"x"]}],'
            '"raw":"red","by_color":{"red":1}}'
        ),
        (
            '{"by_color":{},"raw":null,"color":"red",'
            '"shapes":[{"pins":[{"n":1},{"n":2}]},{"any":[1]}],"last":"red"}'
        ),
    ]:
        assert_equal(_error[Canvas](doc), "accepted")
        var b = doc.as_bytes()
        for i in range(len(b)):
            assert_true(
                _error[Canvas](String(unsafe_from_utf8=b[:i])) != "accepted",
                String(i),
            )
            for c in String('"{}[],:n\\ \x01').as_bytes():
                var bytes = List[Byte](b)
                bytes[i] = c
                var json = String(unsafe_from_utf8=bytes)
                if _error[Value](json) != "accepted":
                    assert_true(_error[Canvas](json) != "accepted", json)
    _check_truncations[Color]('"red"')
    _check_truncations[Shape]('{"empty":[]}')
    _check_truncations[Shape]('{"rect":[3,"x"]}')


def _check_truncations[T: Movable & Deinitable](doc: String) raises:
    var b = doc.as_bytes()
    for i in range(len(b)):
        var json = String(unsafe_from_utf8=b[:i])
        assert_true("InvalidValue" in _error[T](json), json)


def test_invalid_utf8_tag() raises:
    var bytes: List[Byte] = [0x22, 0xFF, 0x22]
    with assert_raises(contains="Invalid UTF-8 in input"):
        _ = from_json[Color](StringSpan(unsafe_from_utf8=Span(bytes)))


# Reads any tag, known or not: the format still has to validate it.
struct AnyTag(Deserializable, Movable):
    def __init__(out self):
        pass

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        var st = d.begin_enum[Self, ["known"]]()
        _ = st.variant_index()
        _ = st.expect_payload[Int]()
        st.end()
        return Self()


def test_invalid_utf8_in_an_unknown_tag() raises:
    assert_equal(_error[AnyTag]('{"other":1}'), "accepted")
    var bytes = List[Byte](String('{"?":1}').as_bytes())
    bytes[2] = 0xFF
    with assert_raises(contains="Invalid UTF-8 in input"):
        _ = from_json[AnyTag](StringSpan(unsafe_from_utf8=Span(bytes)))


union Tree(Writable):
    case leaf()
    case node(OwnedPointer[Self])


def test_nesting_depth() raises:
    comptime DEEP = ParseOptions(max_depth=3)
    var json = String('{"node":{"leaf":[]}}')
    assert_equal(to_json(from_json[Tree, DEEP](json)), json)
    assert_equal(
        _error[Tree, DEEP](String('{"node":', json, "}")),
        "Exceeded maximum nesting depth (InvalidValue)",
    )


# A type's own conformance is used in place of its cases.
enum Level(Deserializable, Serializable, Writable):
    case low
    case high

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        return .high if d.expect_number[DType.int64]() > 15 else .low

    def serialize(self, mut s: Some[Serializer]) raises SerializationError:
        s.serialize_number(Int64(10 if self == .low else 20))


def test_own_conformance_wins() raises:
    assert_equal(to_json(Level.high), "20")
    assert_true(from_json[Level]("20") == .high)


def test_as_variant_arm() raises:
    comptime V = Variant[Int64, Color]
    var json = '{"test_enums.Color":"red"}'
    assert_equal(to_json(V(Color.red)), json)
    assert_true(from_json[V](json)[Color] == .red)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
