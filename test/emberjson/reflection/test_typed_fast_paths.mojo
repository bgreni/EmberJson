# The typed parser's fast paths must read exactly what the general path
# behind them reads: same values, same errors.
#
# Struct keys: a key of a struct with few fields is matched in place,
# unscanned, when the bytes there are one of its names in its quotes. A
# larger struct tries only the field declared after the last key's; any
# other key of it is scanned and then tested against the one name its hash
# picks, where the names have a perfect hash. Whatever nothing matched --
# unknown, escaped, malformed, cut short -- is scanned and resolved by
# `field_index`, as every key once was.
#
# Integers: digits are read eight at a time and then singly, with the wide
# reads unchecked only where 16 bytes follow the number. Each count of
# digits takes a different mix, on either side of that bound. Fewer than
# eight are read on their own, a `-` aside, with no count and no range
# check for a target of 32 bits or more.
#
# Separators: a `,` is tested for before the close, and a number where the
# cursor stands before whitespace is skipped. In a list, 16 bytes or more
# before the end of the input, a `,` with the next element right behind it
# is passed with no check of the bytes left. Whatever surrounds a
# separator, and on both sides of that bound, the same values are read
# and the same errors raised.
#
# Exponents: a float of at most 19 digits is scaled from the digits already
# read; only a longer one is scanned again. Both must round alike.
#
# Booleans: the first byte says which of `true` and `false` to expect, and
# one compare of four bytes accepts either where five bytes are left. What
# fails it, or ends sooner, is the `Parser`'s to read or to refuse.
#
# Raw scalars and `Value` fields: a `Lazy` string that is one plain run is
# passed in one scan, and its UTF-8 is checked only when that scan met a
# non-ASCII byte; any other string is the `Parser`'s. A `Value` field is
# parsed first and its bytes checked after, but for a string with escapes,
# which is checked before it is decoded. Both must end as a check of the
# whole input, then the parse, would.
#
# Map keys: a `Dict[String, V]` keeps a hash of each key, the first eight
# in one vector and the rest in a table that grows. A repeated hash only
# sends the parser back to the earlier keys, which decide: a key is a
# duplicate when its decoded bytes are an earlier key's, wherever the two
# hashes are kept.
#
# String values: one of up to 15 plain ASCII bytes is read from a single
# 16-byte load, which needs 16 bytes of input from its first; any other
# goes through the scan. Every length on either side of that, with every
# kind of byte that ends the plain run at every position, must read as the
# hand-written `Value` parser reads it.
#
# Closing brackets: `has_next` (or a struct's `expect_field_index`) that
# meets its `]` or `}` leaves it for `end`, as emberserde's states say.
# Asked again it gives the same answer, and a reader that ignores the
# answer and reads on meets the bracket, not what follows it.

from std.testing import (
    assert_raises,
    assert_equal,
    assert_false,
    assert_true,
    TestSuite,
)
from std.memory import bitcast
from std.utils import Variant
from emberjson import (
    from_json,
    try_from_json,
    to_json,
    Alias,
    Default,
    LazyString,
    LazyValue,
    ParseOptions,
    Rename,
    Skip,
    StrictOptions,
    Value,
)
from emberjson._serde.deserializer import (
    _key_bits,
    _key_hash,
    _key_slots,
    _KeyHashes,
    EmberJsonCursor,
    EmberJsonDeserializer,
)
from emberserde.deserialize import Deserializable, Deserializer
from emberserde.error import DeserializationError
from emberserde import DenyUnknownFields


@fieldwise_init
struct Rec(Defaultable, Movable):
    var id: Int
    var name: String
    var ok: Bool

    def __init__(out self):
        self.id = 0
        self.name = String()
        self.ok = False


# Every name is two bytes: a guessed length fits whichever key comes next.
@fieldwise_init
struct Pairs(Defaultable, Movable):
    var ab: Int
    var cd: Int
    var ef: Int

    def __init__(out self):
        self.ab = 0
        self.cd = 0
        self.ef = 0


@__annotation(DenyUnknownFields())
@fieldwise_init
struct Strict(Defaultable, Movable):
    var id: Int
    var name: String

    def __init__(out self):
        self.id = 0
        self.name = String()


@fieldwise_init
struct Annotated(Movable):
    var a: Int

    @__annotation(Rename("bee"), Default(7))
    var b: Int

    @__annotation(Skip(), Default(3))
    var c: Int

    var d: Int


# `a`'s alias is `b`'s wire name: the first field that matches binds.
@fieldwise_init
struct Shadowed(Movable):
    @__annotation(Alias("b"))
    var a: Int

    @__annotation(Default(9))
    var b: Int


# Wire names no plain key can spell: with a quote, a backslash, a tab.
@fieldwise_init
struct Odd(Movable):
    @__annotation(Rename('a"b'), Default(0))
    var q: Int

    @__annotation(Rename("a\\b"), Default(0))
    var s: Int

    @__annotation(Rename("a\tb"), Default(0))
    var t: Int


# One such name each: every check that turns the guess off is the only one
# that does.
@fieldwise_init
struct OddQ(Movable):
    @__annotation(Rename('a"b'), Default(0))
    var q: Int


@fieldwise_init
struct OddBs(Movable):
    @__annotation(Rename("a\\b"), Default(0))
    var s: Int


@fieldwise_init
struct OddTab(Movable):
    @__annotation(Rename("a\tb"), Default(0))
    var t: Int


# An alias no plain key can spell, as long as the field's own name.
@fieldwise_init
struct OddAlias(Movable):
    @__annotation(Alias('x"y'))
    var abc: Int


@fieldwise_init
struct _Failure(Movable):
    var kind: String
    var message: String


def _failure_of[
    T: Movable & Deinitable, options: ParseOptions = ParseOptions()
](s: StringSpan) raises -> _Failure:
    var f = _Failure("<did not raise>", "")
    try:
        _ = from_json[T, options](s)
    except e:
        f = _Failure(String(e.kind), e.message)
    return f^


def _check_rec(s: String, id: Int, name: String, ok: Bool) raises:
    var r = from_json[Rec](s)
    assert_equal(r.id, id, s)
    assert_equal(r.name, name, s)
    assert_equal(r.ok, ok, s)


def test_keys_in_declaration_order() raises:
    _check_rec('{"id":7,"name":"x","ok":true}', 7, "x", True)
    _check_rec('{ "id" : 7 , "name" : "x" , "ok" : true }', 7, "x", True)
    _check_rec('{\n  "id": 7,\n  "name": "x",\n  "ok": true\n}', 7, "x", True)
    # Each object guesses from its own first field.
    var l = from_json[List[Rec]](
        '[{"id":1,"name":"a","ok":true},{"ok":true,"name":"b","id":2},'
        '{"id":3,"name":"c","ok":false}]'
    )
    assert_equal(len(l), 3)
    assert_equal(l[1].id, 2)
    assert_equal(l[1].name, "b")
    assert_equal(l[2].id, 3)
    assert_equal(l[2].name, "c")


def test_keys_out_of_declaration_order() raises:
    _check_rec('{"ok":true,"name":"x","id":7}', 7, "x", True)
    _check_rec('{"name":"x","id":7,"ok":true}', 7, "x", True)
    _check_rec('{"name":"x","ok":true,"id":7}', 7, "x", True)
    _check_rec('{"id":7,"ok":true,"name":"x"}', 7, "x", True)
    # An absent field is still missed.
    for s in ['{"ok":true}', '{"name":"x","id":7}', '{"id":7,"ok":true}']:
        assert_equal(_failure_of[Rec](s).kind, "MissingField", s)
    # Unknown keys are skipped wherever they sit, whatever their length.
    _check_rec(
        (
            '{"zz":[1,{"id":9}],"id":7,"nope":null,"name":"x","o":0,"ok":true,'
            '"okay":1}'
        ),
        7,
        "x",
        True,
    )
    # A guessed length that fits another field's name still binds the field
    # the key names.
    for s in [
        '{"ab":1,"cd":2,"ef":3}',
        '{"ef":3,"ab":1,"cd":2}',
        '{"cd":2,"ef":3,"ab":1}',
        '{"ef":3,"cd":2,"ab":1}',
        '{"ef":3,"xy":0,"ab":1,"zz":0,"cd":2}',
    ]:
        var p = from_json[Pairs](s)
        assert_equal(p.ab, 1, s)
        assert_equal(p.cd, 2, s)
        assert_equal(p.ef, 3, s)


def test_keys_that_almost_match() raises:
    # The guessed length, other bytes; one byte longer or shorter; a name
    # with a tail; a name cut short. All unknown, all skipped.
    for s in [
        '{"ix":1,"id":7,"nama":2,"name":"x","oj":3,"ok":true}',
        '{"idx":1,"id":7,"i":2,"name":"x","ok":true}',
        '{"id2":1,"id":7,"name2":2,"nam":3,"name":"x","okk":4,"ok":true}',
        '{"":1,"id":7,"ID":2,"name":"x","Name":3,"ok":true}',
    ]:
        _check_rec(s, 7, "x", True)
    # A quote where the guessed key would end, behind an escape: the key
    # goes on.
    _check_rec('{"id":7,"na\\"":1,"name":"x","ok":true}', 7, "x", True)
    _check_rec('{"i\\"":1,"id":7,"name":"x","ok":true}', 7, "x", True)
    # A name spelled with an escape is still that name.
    _check_rec('{"\\u0069d":7,"n\\u0061me":"x","o\\u006b":true}', 7, "x", True)
    _check_rec('{"id":7,"n\\u0061me":"x","ok":true}', 7, "x", True)
    # Under `DenyUnknownFields` a near miss is reported by its own name.
    for key in ["ix", "idx", "i", "", "nam", "name2", "nama"]:
        var f = _failure_of[Strict](String(t'{{"id":1,"{key}":2}}'))
        assert_equal(f.kind, "UnknownField")
        assert_equal(f.message, String(t"Unknown field: {key}"))
    assert_equal(from_json[Strict]('{"id":1,"name":"x"}').name, "x")
    assert_equal(from_json[Strict]('{"name":"x","id":1}').id, 1)


def test_malformed_keys_of_the_guessed_length() raises:
    # A raw control byte in a key is an error wherever it sits and whatever
    # the key would have matched.
    for s in [
        '{"i\x01":1}',
        '{"id":1,"na\x01e":2}',
        '{"id":1,"nam\n":2}',
        '{"id":1,"name":"x","o\x1f":2}',
    ]:
        var f = _failure_of[Rec](s)
        assert_equal(f.kind, "InvalidValue", s)
        assert_true("Control characters must be escaped" in f.message, s)
        assert_equal(_failure_of[Strict](s).message, f.message, s)
    # Bytes that are not UTF-8, in a key of the guessed length.
    var bad = List[Byte]('{"id":1,"na'.as_bytes())
    bad.append(0xFF)
    bad.extend('e":2,"name":"x","ok":true}'.as_bytes())
    var input = StringSpan(unsafe_from_utf8=Span(bad))
    assert_true("Invalid UTF-8" in _failure_of[Rec](input).message)
    var r = from_json[Rec, ParseOptions(validate_utf8=False)](input)
    assert_equal(r.id, 1)
    assert_equal(r.name, "x")
    # The matched key still needs its colon.
    for s in ['{"id" 1}', '{"id"}', '{"id",', '{"id":1,"name" "x"}', '{"id"']:
        assert_equal(_failure_of[Rec](s).kind, "InvalidValue", s)


def test_repeated_keys() raises:
    for s in [
        '{"id":1,"id":2}',
        '{"id":1,"name":"x","name":"y"}',
        '{"id":1,"name":"x","ok":true,"id":2}',
        '{"ok":true,"id":1,"ok":false}',
    ]:
        assert_equal(_failure_of[Rec](s).kind, "DuplicateField", s)
    for s in [
        '{"ab":1,"ab":2}',
        '{"ab":1,"cd":2,"cd":3}',
        '{"ef":1,"ab":2,"ef":3}',
        '{"ab":1,"cd":2,"ef":3,"ab":4}',
    ]:
        assert_equal(_failure_of[Pairs](s).kind, "DuplicateField", s)


def test_repeated_keys_allowed_take_the_last() raises:
    comptime O = ParseOptions(strict_mode=StrictOptions.ALLOW_DUPLICATE_KEYS)
    for s in [
        String('{"id":1,"id":7,"name":"x","ok":true}'),
        String('{"id":1,"name":"a longer string than fits inline","ok":true')
        + ',"name":"x","id":7}',
        String('{"ok":false,"name":"","id":7,"n\\u0061me":"x","ok":true}'),
        String('{"zz":1,"id":1,"zz":2,"id":2,"id":7,"name":"x","ok":true}'),
    ]:
        var r = from_json[Rec, O](s)
        assert_equal(r.id, 7, s)
        assert_equal(r.name, "x", s)
        assert_equal(r.ok, True, s)
        assert_equal(_failure_of[Rec](s).kind, "DuplicateField", s)
    # Each struct inside another, and a list, which is replaced whole.
    var l = from_json[List[Dict[String, Pairs]], O](
        '[{"p":{"ab":1,"cd":2,"ef":3,"ab":4}}]'
    )
    assert_equal(l[0]["p"].ab, 4)
    # An earlier value still has to be one of the field's type.
    with assert_raises(contains="at .id"):
        _ = from_json[Rec, O]('{"id":"x","id":7,"name":"x","ok":true}')


def test_input_ends_at_every_byte() raises:
    # Every proper prefix is an error, whichever read the end falls on:
    # the opening quote, inside the key, on its closing quote, the colon.
    for s in [
        String('{"id":7,"name":"x","ok":true}'),
        String('{"ok":true,"name":"x","id":7}'),
        String('{ "id" : 7 , "name" : "x" , "ok" : true }'),
        String('{"id":7,"zz":1,"name":"x","ok":true}'),
    ]:
        for n in range(s.byte_length()):
            var cut = StringSpan(unsafe_from_utf8=s.as_bytes()[0:n])
            assert_equal(
                _failure_of[Rec](cut).kind, "InvalidValue", String(cut)
            )
        _check_rec(s, 7, "x", True)
    # A key is the last thing in the input, with and without its quote.
    for s in ['{"id', '{"id"', '{"id":1,"name', '{"id":1,"name"', '{"', "{"]:
        assert_equal(_failure_of[Rec](s).kind, "InvalidValue", s)
        assert_equal(_failure_of[Strict](s).kind, "InvalidValue", s)


def test_annotated_fields() raises:
    # The guess is the wire name's length, and a skipped field has none.
    var a = from_json[Annotated]('{"a":1,"bee":2,"d":4}')
    assert_equal(a.a, 1)
    assert_equal(a.b, 2)
    assert_equal(a.c, 3)
    assert_equal(a.d, 4)
    # The declared name of a renamed field, and a skipped field's name,
    # are unknown keys.
    a = from_json[Annotated]('{"a":1,"b":5,"c":6,"d":4}')
    assert_equal(a.b, 7)
    assert_equal(a.c, 3)
    assert_equal(a.d, 4)
    a = from_json[Annotated]('{"d":4,"c":6,"bee":2,"a":1}')
    assert_equal(a.a, 1)
    assert_equal(a.b, 2)
    assert_equal(a.c, 3)
    assert_equal(a.d, 4)
    assert_equal(
        _failure_of[Annotated]('{"a":1,"bee":2,"c":6}').kind, "MissingField"
    )
    # An alias binds before a later field's wire name does.
    assert_equal(from_json[Shadowed]('{"a":1}').b, 9)
    assert_equal(from_json[Shadowed]('{"b":1}').a, 1)
    assert_equal(_failure_of[Shadowed]('{"a":1,"b":2}').kind, "DuplicateField")


def test_field_index_for_another_struct() raises:
    # The state's guess is for the struct each call names, which nothing
    # holds to the one the object was begun as: past `Pairs`' three fields
    # it is no guess for `Lone`, not a read past `Lone`'s one.
    var wire = String('{"ab":1,"cd":2,"ef":3,"id":4}')
    var c = EmberJsonCursor(wire)
    var d = EmberJsonDeserializer(c=Pointer(to=c))
    var st = d.begin_struct[Pairs]()
    for i in range(3):
        assert_equal(st.expect_field_index[Pairs]().value(), i)
        assert_equal(st.expect_field_value[Int](), i + 1)
    assert_equal(st.expect_field_index[Lone]().value(), 0)
    assert_equal(st.expect_field_value[Int](), 4)
    assert_false(Bool(st.expect_field_index[Lone]()))
    st.end()
    assert_equal(c.p.data.dist(), 0)
    # The same where the guess indexes a table: past `Keys`' nine fields
    # it is clamped to `Long`'s four, whose key is then hashed.
    var keys = _key_names()
    keys.append("b")
    var wide = _object(keys, _one_up_to(len(keys)))
    var c2 = EmberJsonCursor(wide)
    var d2 = EmberJsonDeserializer(c=Pointer(to=c2))
    var st2 = d2.begin_struct[Keys]()
    for i in range(len(keys) - 1):
        assert_equal(st2.expect_field_index[Keys]().value(), i)
        assert_equal(st2.expect_field_value[Int](), i + 1)
    assert_equal(st2.expect_field_index[Long]().value(), 0)
    assert_equal(st2.expect_field_value[Int](), len(keys))
    assert_false(Bool(st2.expect_field_index[Long]()))
    st2.end()
    assert_equal(c2.p.data.dist(), 0)


def test_names_no_plain_key_can_spell() raises:
    # Reached through their escapes only.
    var o = from_json[Odd]('{"a\\"b":1,"a\\\\b":2,"a\\tb":3}')
    assert_equal(o.q, 1)
    assert_equal(o.s, 2)
    assert_equal(o.t, 3)
    # The same bytes unescaped are not those names: a key that ends at its
    # first quote, a `\b` escape, a raw control byte.
    assert_equal(_failure_of[Odd]('{"a"b":1}').kind, "InvalidValue")
    o = from_json[Odd]('{"a\\b":2}')
    assert_equal(o.s, 0)
    assert_true(
        "Control characters must be escaped"
        in _failure_of[Odd]('{"a\tb":3}').message
    )
    assert_equal(
        _failure_of[OddQ]('{"a"b":1}').message,
        "Expected ':' after an object key, received: 'b'",
    )
    assert_equal(from_json[OddBs]('{"a\\b":2}').s, 0)
    assert_true(
        "Control characters must be escaped"
        in _failure_of[OddTab]('{"a\tb":3}').message
    )
    assert_equal(from_json[OddAlias]('{"x\\"y":1}').abc, 1)
    assert_equal(from_json[OddAlias]('{"abc":1}').abc, 1)
    assert_equal(_failure_of[OddAlias]('{"x"y":1}').kind, "InvalidValue")


# Names whose closing quote ends a word (`sixsix`), precedes its end
# (`fives`) and starts the next (`seven_b`); pairs of one length that share
# their first eight quoted bytes, or their last; one of exactly three words.
@fieldwise_init
struct Keys(Movable):
    var a: Int
    var fives: Int
    var sixsix: Int
    var seven_b: Int
    var created_at: Int
    var updated_at: Int
    var profile_link_color: Int
    var profile_text_color: Int
    var a234567890123456789012: Int


@__annotation(DenyUnknownFields())
@fieldwise_init
struct StrictKeys(Movable):
    var a: Int
    var fives: Int
    var sixsix: Int
    var seven_b: Int
    var created_at: Int
    var updated_at: Int
    var profile_link_color: Int
    var profile_text_color: Int
    var a234567890123456789012: Int


# Two names of one length that start and end with the same eight bytes: no
# hash tells them apart, and there are too many fields to try each.
@fieldwise_init
struct Twins(Movable):
    var aaaaaaa_x_bbbbbbb: Int
    var aaaaaaa_y_bbbbbbb: Int
    var c: Int
    var d: Int
    var e: Int
    var f: Int
    var g: Int
    var h: Int
    var i: Int


# The longest name a table entry holds (38 bytes: five words with its
# quotes) and one byte more.
@fieldwise_init
struct Long(Movable):
    var b: Int
    var f0123456789012345678901234567890123456: Int
    var t01234567890123456789012345678901234567: Int
    var z: Int


@fieldwise_init
struct Accents(Movable):
    @__annotation(Rename("clé"))
    var key: Int

    @__annotation(Rename("日本語"))
    var lang: Int


struct NoFields(Defaultable, Movable):
    def __init__(out self):
        pass


def _key_names() -> List[String]:
    return [
        "a",
        "fives",
        "sixsix",
        "seven_b",
        "created_at",
        "updated_at",
        "profile_link_color",
        "profile_text_color",
        "a234567890123456789012",
    ]


def _object(keys: List[String], values: List[Int]) -> String:
    var s = String("{")
    for i in range(len(keys)):
        if i > 0:
            s += ","
        s += String(t'"{keys[i]}":{values[i]}')
    return s + "}"


def _one_up_to(count: Int) -> List[Int]:
    var values = List[Int]()
    for i in range(count):
        values.append(i + 1)
    return values^


def _respell(name: String, at: Int, by: StringSpan) -> String:
    """`name` with the byte at `at` replaced by `by`."""
    var b = name.as_bytes()
    return (
        String(StringSpan(unsafe_from_utf8=b[0:at]))
        + by
        + String(StringSpan(unsafe_from_utf8=b[at + 1 : len(b)]))
    )


# Far from the end of the input no key is short of a table entry's bytes.
comptime _FAR = "                                                "


def _hashed[T: AnyType]() -> Bool:
    return _key_slots[T]()[1 << _key_bits[T]()] != 0


def test_struct_key_tables() raises:
    # The structs below exercise what their comments say only while these
    # hold: a hash for the first three, none to be found for the fourth,
    # and names few and short enough in the last (as in `Rec` and `Pairs`)
    # to try each.
    assert_true(_hashed[Keys]())
    assert_true(_hashed[StrictKeys]())
    assert_true(_hashed[Long]())
    assert_false(_hashed[Twins]())
    assert_false(_hashed[Accents]())


def test_keys_of_every_length_in_every_rotation() raises:
    var names = _key_names()
    var count = len(names)
    var want = _object(names, _one_up_to(count))
    for first in range(count):
        # Forwards from each field, and backwards.
        for step in [1, count - 1]:
            var keys = List[String]()
            var values = List[Int]()
            for i in range(count):
                var f = (first + i * step) % count
                keys.append(names[f])
                values.append(f + 1)
            var doc = _object(keys, values)
            for d in [doc, doc + _FAR]:
                assert_equal(to_json(from_json[Keys](d)), want, d)
                assert_equal(to_json(from_json[StrictKeys](d)), want, d)
            for n in range(doc.byte_length()):
                var cut = StringSpan(unsafe_from_utf8=doc.as_bytes()[0:n])
                assert_equal(
                    _failure_of[Keys](cut).kind, "InvalidValue", String(cut)
                )


def test_keys_one_byte_from_a_name() raises:
    var names = _key_names()
    var count = len(names)
    var want = _object(names, _one_up_to(count))
    for i in range(count):
        ref name = names[i]
        var near = List[String]()
        near.append(name + "x")
        near.append(_respell(name, name.byte_length() - 1, ""))
        for at in range(name.byte_length()):
            near.append(_respell(name, at, "Z"))
        for key in near:
            # Where the name itself is guessed, and after the last field.
            for at in [i, count]:
                var keys = names.copy()
                var values = _one_up_to(count)
                keys.insert(at, key)
                values.insert(at, 0)
                var doc = _object(keys, values)
                for d in [doc, doc + _FAR]:
                    assert_equal(to_json(from_json[Keys](d)), want, d)
                    var f = _failure_of[StrictKeys](d)
                    assert_equal(f.kind, "UnknownField", d)
                    assert_equal(f.message, String(t"Unknown field: {key}"), d)


def test_keys_with_a_byte_no_table_entry_has() raises:
    var names = _key_names()
    var count = len(names)
    var want = _object(names, _one_up_to(count))
    var digits = "0123456789abcdef".as_bytes()
    for i in range(count):
        for at in range(names[i].byte_length()):
            # An escape spells the same name.
            var byte = Int(names[i].as_bytes()[at])
            var escape = List[Byte]("\\u00".as_bytes())
            escape.append(digits[byte >> 4])
            escape.append(digits[byte & 15])
            var keys = names.copy()
            keys[i] = _respell(
                names[i], at, StringSpan(unsafe_from_utf8=Span(escape))
            )
            var doc = _object(keys, _one_up_to(count))
            for d in [doc, doc + _FAR]:
                assert_equal(to_json(from_json[Keys](d)), want, d)
                assert_equal(to_json(from_json[StrictKeys](d)), want, d)
            # A raw control byte is an error whatever it stands in.
            keys[i] = _respell(names[i], at, "\x01")
            doc = _object(keys, _one_up_to(count))
            for d in [doc, doc + _FAR]:
                for message in [
                    _failure_of[Keys](d).message,
                    _failure_of[StrictKeys](d).message,
                ]:
                    assert_true(
                        "Control characters must be escaped" in message, d
                    )


def test_names_no_hash_tells_apart() raises:
    var want = String(
        '{"aaaaaaa_x_bbbbbbb":1,"aaaaaaa_y_bbbbbbb":2,"c":3,"d":4,"e":5,'
        '"f":6,"g":7,"h":8,"i":9}'
    )
    for doc in [
        want,
        (
            '{"i":9,"h":8,"g":7,"f":6,"e":5,"d":4,"c":3,'
            '"aaaaaaa_y_bbbbbbb":2,"aaaaaaa_x_bbbbbbb":1}'
        ),
        (
            '{"aaaaaaa_y_bbbbbbb":2,"aaaaaaa_z_bbbbbbb":0,"c":3,"e":5,"d":4,'
            '"aaaaaaa_x_bbbbbbb":1,"g":7,"f":6,"i":9,"h":8}'
        ),
    ]:
        for d in [doc, doc + _FAR]:
            assert_equal(to_json(from_json[Twins](d)), want, d)


def test_names_up_to_and_past_a_table_entry() raises:
    comptime FITS = "f0123456789012345678901234567890123456"
    comptime OVER = "t01234567890123456789012345678901234567"
    var want = String(t'{{"b":1,"{FITS}":2,"{OVER}":3,"z":4}}')
    for doc in [
        want,
        String(t'{{"z":4,"{OVER}":3,"{FITS}":2,"b":1}}'),
        String(t'{{"{OVER}":3,"b":1,"z":4,"{FITS}":2}}'),
        # One byte more than the first, one fewer than the second.
        String(t'{{"b":1,"{FITS}7":0,"{FITS}":2,"z":4,"{OVER}":3}}'),
        String(
            t'{{"t0123456789012345678901234567890123456":0,"b":1,"{FITS}":2,"{OVER}":3,"z":4}}'
        ),
    ]:
        for d in [doc, doc + _FAR]:
            assert_equal(to_json(from_json[Long](d)), want, d)


def test_names_that_are_not_ascii() raises:
    for doc in [
        '{"clé":1,"日本語":2}',
        '{"日本語":2,"clé":1}',
        '{"cl\\u00e9":1,"\\u65e5本語":2}',
        '{"cle":0,"日本":0,"clé":1,"日本語語":0,"日本語":2}',
    ]:
        for d in [String(doc), doc + _FAR]:
            var a = from_json[Accents](d)
            assert_equal(a.key, 1, d)
            assert_equal(a.lang, 2, d)
    # A name's first bytes, then one that ends no character.
    var bad = List[Byte]('{"cl'.as_bytes())
    bad.append(0xC3)
    bad.extend('":1,"日本語":2}'.as_bytes())
    bad.extend(_FAR.as_bytes())
    var input = StringSpan(unsafe_from_utf8=Span(bad))
    assert_true("Invalid UTF-8" in _failure_of[Accents](input).message)


def test_struct_with_no_fields() raises:
    _ = from_json[NoFields]("{}")
    _ = from_json[NoFields]('{"a":1,"bb":[2,{"c":3}]}')
    _ = from_json[NoFields]('{"a":1,"bb":[2,{"c":3}]}' + _FAR)
    assert_equal(_failure_of[NoFields]('{"a":1').kind, "InvalidValue")


# Sixteen bytes after a number: it is read unchecked.
comptime _PAD = "                "


def _int_kind[T: Movable & Deinitable](s: String) raises -> String:
    """The failure kind of `s` as a `T`, the same wherever `s` ends: at the
    end of the input, far from it, and as a list's element."""
    var kind = _failure_of[T](s).kind
    assert_equal(_failure_of[T](s + _PAD).kind, kind, s)
    var in_list = String("[1,") + s + "]"
    assert_equal(_failure_of[List[T]](in_list).kind, kind, in_list)
    assert_equal(_failure_of[List[T]](in_list + _PAD).kind, kind, in_list)
    return kind


def _check_int(s: String, want: Int) raises:
    assert_equal(from_json[Int](s), want, s)
    assert_equal(from_json[Int](s + _PAD), want, s)
    for doc in [String("[") + s + "," + s, String("[ ") + s + " , " + s]:
        var l = from_json[List[Int]](doc + _PAD + "]")
        assert_equal(l[0], want, doc)
        assert_equal(l[1], want, doc)
    assert_equal(from_json[Value](s), Value(want), s)
    assert_equal(from_json[Value](s + _PAD), Value(want), s)
    _check_rec('{"id":' + s + ',"name":"x","ok":true}', want, "x", True)


def test_integers_of_every_length() raises:
    # 1-18 digits: none, one or two 8-digit steps, then 0-7 single digits.
    var s = String()
    var nines = String()
    var want = 0
    var want_nines = 0
    for n in range(1, 19):
        s += String(n % 10)
        want = want * 10 + n % 10
        nines += "9"
        want_nines = want_nines * 10 + 9
        _check_int(s, want)
        _check_int("-" + s, -want)
        _check_int(nines, want_nines)
        _check_int("-" + nines, -want_nines)
    _check_int("0", 0)
    _check_int("-0", 0)
    # Digits that are not the number's: the next element's, a fraction's.
    var l = from_json[List[Int]]("[1,23456789,12345678,9]")
    assert_equal(l[0], 1)
    assert_equal(l[1], 23456789)
    assert_equal(l[2], 12345678)
    assert_equal(l[3], 9)
    assert_equal(from_json[Value]("1234567.12345678"), Value(1234567.12345678))
    assert_equal(from_json[Value]("12345678.1234567"), Value(12345678.1234567))


def test_integer_range_ends() raises:
    # 19 digits fit the fast read; 20 take the general one.
    _check_int("9223372036854775807", Int.max)
    _check_int("-9223372036854775808", Int.min)
    for s in ["9223372036854775808", "-9223372036854775809"]:
        assert_equal(_int_kind[Int](s), "TypeMismatch", s)
    for s in [
        "18446744073709551616",
        "99999999999999999999",
        "100000000000000000000",
        "-1",
        "-10",
        "-12345678",
    ]:
        assert_equal(_int_kind[UInt64](s), "TypeMismatch", s)
    for pad in ["", _PAD]:
        # A negative zero is a zero.
        assert_equal(from_json[UInt64](String("-0") + pad), 0)
        assert_equal(from_json[UInt8](String("-0") + pad), 0)
        assert_equal(
            from_json[UInt64](String("9999999999999999999") + pad),
            9999999999999999999,
        )
        assert_equal(
            from_json[UInt64](String("18446744073709551615") + pad), UInt64.max
        )
        assert_equal(
            from_json[Value](String("18446744073709551615") + pad),
            Value(UInt64.max),
        )
        assert_true(
            from_json[Value](String("18446744073709551616") + pad).is_float()
        )
        assert_true(
            from_json[Value](String("-9223372036854775809") + pad).is_float()
        )
        assert_equal(from_json[Int8](String("-128") + pad), -128)
        assert_equal(from_json[UInt8](String("255") + pad), 255)
    for s in ["128", "-129", "12345678"]:
        assert_equal(_int_kind[Int8](s), "TypeMismatch", s)
    assert_equal(_int_kind[UInt8]("256"), "TypeMismatch")


def test_tokens_that_are_not_integers() raises:
    for s in [
        "01",
        "-01",
        "00",
        "012345678",
        "0123456789012345678",
        "-",
        "+1",
        "1a",
        "12345678a",
        "1234567a9",
        "123456789a",
        "1234567890123456789a",
        "1-",
        "1 2",
        "12345678 9",
    ]:
        assert_equal(_int_kind[Int](s), "InvalidValue", s)
        assert_equal(_failure_of[Value](s).kind, "InvalidValue", s)
        assert_equal(_failure_of[Value](s + _PAD).kind, "InvalidValue", s)
    for s in ["1.5", "12345678.5", "1e2", "12345678e1", '"1"', "true"]:
        assert_equal(_int_kind[Int](s), "TypeMismatch", s)
    for s in ["1.", "1.a", "1e", "12345678.", "12345678e+"]:
        assert_equal(_int_kind[Int](s), "InvalidValue", s)
    # The input ends inside a list, after each count of digits.
    var s = String("[")
    for n in range(1, 20):
        s += String(n % 10)
        assert_equal(_failure_of[List[Int]](s).kind, "InvalidValue", s)
        assert_equal(_failure_of[List[Int]](s + ",").kind, "InvalidValue", s)


def _failure_as_value(bytes: List[Byte]) raises -> _Failure:
    return _failure_of[Value](StringSpan(unsafe_from_utf8=Span(bytes)))


def _same_as_value[T: Movable & Deinitable](bytes: List[Byte]) raises:
    """`bytes` ends as a `T` as it ends as a `Value`: accepted, or refused
    with the same kind and message."""
    var s = StringSpan(unsafe_from_utf8=Span(bytes))
    var want = _failure_as_value(bytes)
    var got = _failure_of[T](s)
    assert_equal(got.kind, want.kind, String(s))
    assert_equal(got.message, want.message, String(s))


def test_booleans_wherever_they_end() raises:
    # At the end of the input, one to four bytes before it and far from
    # it: alone, in a list and in a struct.
    for pad in ["", " ", "  ", "   ", "    ", _PAD]:
        assert_true(from_json[Bool](String("true") + pad))
        assert_false(from_json[Bool](String("false") + pad))
        assert_true(from_json[Bool](String(pad) + "true"))
        assert_false(from_json[Bool](String(pad) + "false"))
        for doc in [
            "[true,false,false,true]",
            "[ true , false,\n false ,true ]",
            "[true ,false\t,false\r\n,true\n]",
        ]:
            var l = from_json[List[Bool]](String(doc) + pad)
            assert_equal(len(l), 4, doc)
            assert_true(l[0] and not l[1] and not l[2] and l[3], doc)
        _check_rec('{"id":7,"name":"x","ok":false}' + pad, 7, "x", False)
        _check_rec('{"id":7,"name":"x","ok":true}' + pad, 7, "x", True)
        _check_rec('{"ok":false,"id":7,"name":"x"}' + pad, 7, "x", False)
        _check_rec('{"ok":true ,"id":7,"name":"x"}' + pad, 7, "x", True)
    assert_true(from_json[List[Optional[Bool]]]("[null,true]")[1].value())
    assert_false(from_json[List[Optional[Bool]]]("[false,null]")[0].value())


def test_tokens_that_are_not_booleans() raises:
    # Each is refused as the `Value` parser refuses it, wherever it ends.
    for s in [
        "t",
        "tr",
        "tru",
        "truE",
        "trux",
        "True",
        "TRUE",
        "talse",
        "tfalse",
        "ttrue",
        "f",
        "fa",
        "fal",
        "fals",
        "falsE",
        "falsx",
        "fAlse",
        "False",
        "frue",
        "ftrue",
        "ffalse",
        "fals\\u0065",
        "truefalse",
        "falsetrue",
        "true1",
        "false0",
        "true-",
        'true"',
        "falsee",
        "truee",
        "true{",
        "false[",
    ]:
        for pad in ["", " ", _PAD]:
            var root = String(s) + pad
            assert_equal(
                _failure_as_value(List(root.as_bytes())).kind, "InvalidValue", s
            )
            _same_as_value[Bool](List(root.as_bytes()))
            for doc in [
                String("[") + s + "]" + pad,
                String("[true,") + s + pad,
                String("[false, ") + s + " ,true]" + pad,
            ]:
                _same_as_value[List[Bool]](List(doc.as_bytes()))
            var field = String('{"id":7,"name":"x","ok":') + s + "}" + pad
            var got = _failure_of[Rec](field)
            var want = _failure_of[Value](field)
            assert_equal(got.kind, want.kind, field)
            assert_equal(got.message, want.message, field)
    # Another value where a bool belongs is a mismatch, not malformed.
    for s in ["null", "1", '"true"', "[true]", "{}", "0.5"]:
        for doc in [String(s), String(s) + _PAD]:
            assert_equal(_failure_of[Bool](doc).kind, "TypeMismatch", doc)
        var in_list = String("[true,") + s + "]"
        assert_equal(_failure_of[List[Bool]](in_list).kind, "TypeMismatch", s)


def test_every_byte_after_a_boolean() raises:
    # `true` and `false` end at whitespace, a separator or a close, and at
    # nothing else: any other byte is glued to them.
    comptime RAW = ParseOptions(validate_utf8=False)
    for b in range(256):
        for lit in ["true", "false"]:
            for post in ["", "]", "]" + _PAD]:
                var bytes = _joined(String("[") + lit, [Byte(b)], post)
                _same_as_value[List[Bool]](bytes)
                var s = StringSpan(unsafe_from_utf8=Span(bytes))
                var got = _failure_of[List[Bool], RAW](s)
                var want = _failure_of[Value, RAW](s)
                assert_equal(got.kind, want.kind, String(b))
                assert_equal(got.message, want.message, String(b))


def test_boolean_input_ends_at_every_byte() raises:
    for s in [
        String("[true,false,true]"),
        String("[false,true,false]"),
        String("[ false , true ]"),
        String('{"id":7,"name":"x","ok":false}'),
        String('{"ok":false,"id":7,"name":"x"}'),
        String('{"ok":true,"id":7,"name":"x"}'),
    ]:
        for n in range(s.byte_length()):
            var cut = List(s.as_bytes()[0:n])
            var span = StringSpan(unsafe_from_utf8=Span(cut))
            if s.as_bytes()[0] == Byte(ord("[")):
                _same_as_value[List[Bool]](cut)
            else:
                assert_equal(
                    _failure_of[Rec](span).kind, "InvalidValue", String(span)
                )
    for s in ["true", "false"]:
        for n in range(1, s.byte_length()):
            var cut = List(s.as_bytes()[0:n])
            _same_as_value[Bool](cut)
            _same_as_value[List[Bool]](_joined("[", cut, ""))


comptime _BAD_UTF8 = "Invalid UTF-8 in input"
comptime _L = LazyValue[ImmAnyOrigin]
comptime _LS = LazyString[ImmAnyOrigin]


struct Loose[o: ImmOrigin](Defaultable, Movable):
    var any: Optional[Value]
    var raw: Optional[LazyString[Self.o]]
    var name: Optional[String]

    def __init__(out self):
        self.any = None
        self.raw = None
        self.name = None


def _joined(pre: String, mid: List[Byte], post: String) -> List[Byte]:
    var bytes = List[Byte](pre.as_bytes())
    bytes.extend(Span(mid))
    bytes.extend(post.as_bytes())
    return bytes^


def _message_of[T: Movable & Deinitable](bytes: List[Byte]) raises -> String:
    """How `bytes` fails as a `T`, the same with spaces after it (so that
    what it holds is met in whole words and chunks, not the input's last
    bytes): the message, or "accepted"."""
    var padded = bytes.copy()
    padded.extend(_PAD.as_bytes())
    padded.extend(_PAD.as_bytes())
    var f = _failure_of[T](StringSpan(unsafe_from_utf8=Span(bytes)))
    var g = _failure_of[T](StringSpan(unsafe_from_utf8=Span(padded)))
    var shown = String(StringSpan(unsafe_from_utf8=Span(bytes)))
    assert_equal(f.kind, g.kind, shown)
    if f.kind == "<did not raise>":
        return "accepted"
    return f.message.copy()


def _span_of(l: _L) -> String:
    return String(StringSpan(unsafe_from_utf8=l._data))


def test_raw_scalar_spans() raises:
    # A captured scalar is its token's bytes, quotes included, wherever it
    # ends: on the input's last byte, before a separator, before spaces.
    for tok in [
        '""',
        '"a"',
        '"abcdef"',
        '"abcdefg"',
        '"abcdefgh"',
        '"0123456789abcd"',
        '"0123456789abcde"',
        '"0123456789abcdef"',
        '"0123456789abcdef0123456789abcdef"',
        '"é"',
        '"abcdefé"',
        '"0123456789abcdé 日本語 🔥"',
        '"a\\nb"',
        '"\\u00e9"',
        '"\\\\"',
        '"\\""',
        '"é\\n"',
        "0",
        "-12.5e3",
        "12345678901234567890",
        "true",
        "false",
        "null",
    ]:
        var want = from_json[Value](tok)
        for s in [String(tok), tok + _PAD, " " + tok + " "]:
            var l = from_json[_L](s)
            assert_equal(_span_of(l), tok, s)
            assert_equal(l.get(), want, s)
        for s in ["[" + tok + "," + tok + "]", "[ " + tok + " , " + tok + " ]"]:
            var ls = from_json[List[_L]](s)
            assert_equal(len(ls), 2, s)
            assert_equal(_span_of(ls[0]), tok, s)
            assert_equal(_span_of(ls[1]), tok, s)
        var d = from_json[Dict[String, _L]]('{"k":' + tok + "}")
        assert_equal(_span_of(d["k"]), tok, tok)
        if tok.startswith('"'):
            var r = from_json[_LS](tok)
            assert_equal(String(StringSpan(unsafe_from_utf8=r._data)), tok, tok)
            assert_equal(r.get(), from_json[String](tok), tok)
            var o = from_json[Loose[ImmAnyOrigin]]('{"raw":' + tok + "}")
            assert_equal(o.raw.value().get(), from_json[String](tok), tok)


def test_raw_string_utf8_at_every_position() raises:
    # A plain string of every length up to three chunks, with bytes that
    # are not ASCII at every position: valid, they are kept; not valid,
    # they are the error, in the first word, in a chunk or in the tail.
    var bad: List[List[Byte]] = [[0xFF], [0xC3], [0xC0, 0x80], [0x80]]
    for n in range(0, 49):
        for i in range(0, n + 1):
            var pre = String('"') + String("x") * i
            var post = String("x") * (n - i) + '"'
            var good = pre + "é" + post
            assert_equal(_span_of(from_json[_L](good)), good)
            assert_equal(from_json[_LS](good).get(), from_json[String](good))
            assert_equal(
                _span_of(from_json[List[_L]]("[" + good + "]")[0]), good
            )
            for b in bad:
                var s = _joined(pre, b, post)
                assert_equal(_message_of[_L](s), _BAD_UTF8, good)
                assert_equal(_message_of[_LS](s), _BAD_UTF8, good)
                var in_list = _joined("[1," + pre, b, post + "]")
                assert_equal(_message_of[List[_L]](in_list), _BAD_UTF8, good)
                var in_struct = _joined('{"raw":' + pre, b, post + "}")
                assert_equal(
                    _message_of[Loose[ImmAnyOrigin]](in_struct),
                    _BAD_UTF8,
                    good,
                )


def test_raw_strings_the_scan_does_not_pass() raises:
    # Behind an escape the bytes are still checked, and an escape that
    # hides them, or the end of the input, changes nothing.
    var bad: List[List[Byte]] = [[0xFF], [0xC0, 0x80]]
    for pre in ['"a\\n', '"\\u00e9', '"0123456789abcdef\\t', '"a\\', '"a']:
        for b in bad:
            for post in ['"', 'x"', "", "x"]:
                var s = _joined(pre, b, post)
                assert_equal(_message_of[_L](s), _BAD_UTF8, pre + post)
                assert_equal(_message_of[_LS](s), _BAD_UTF8, pre + post)
                var in_list = _joined("[" + pre, b, post + "]")
                assert_equal(
                    _message_of[List[_L]](in_list), _BAD_UTF8, pre + post
                )
    # What is no string, or not a whole one, fails as it does read as a
    # `String`: every proper prefix, escapes and control bytes included.
    for tok in [
        '"abcdefghijklmnopqrstuvwxyz"',
        '"abc\\ndef\\u00e9ghi"',
        '"é日本語🔥"',
    ]:
        for n in range(tok.byte_length()):
            var cut = List[Byte](tok.as_bytes()[0:n])
            var want = _message_of[String](cut)
            assert_true(want != "accepted", tok)
            assert_equal(_message_of[_LS](cut), want, tok)
            assert_equal(_message_of[_L](cut), want, tok)
    for s in ['"a\\x"', '"a\\u12"', '"a\\uD800"', '"a\tb"', '"\x01"', '"a\nb"']:
        var want = _failure_of[String](s)
        assert_equal(want.kind, "InvalidValue", s)
        assert_equal(_failure_of[_LS](s).message, want.message, s)
        assert_equal(_failure_of[_L](s).message, want.message, s)
        assert_equal(
            _failure_of[List[_L]]("[" + s + "]").message,
            _failure_of[List[String]]("[" + s + "]").message,
            s,
        )
    for s in ["1", "true", "null", "[]", "{}", "x", ""]:
        assert_equal(
            _failure_of[_LS](s).message, _failure_of[String](s).message, s
        )
    # A token glued to the scalar is an error, never part of the capture.
    for s in ['"a"x', '"a""b"', '"a"1', "1x", "truex", "nullnull", '1"a"']:
        for root in [s, s + _PAD]:
            var want = _failure_of[Value](root)
            assert_equal(want.kind, "InvalidValue", s)
            assert_equal(_failure_of[_L](root).message, want.message, s)
            assert_equal(
                _failure_of[Optional[Value]](root).message, want.message, s
            )
        assert_equal(
            _failure_of[List[_L]]("[" + s + "]").kind, "InvalidValue", s
        )


def test_value_field_matches_value() raises:
    # A `Value` read inside a typed parse is the `Value` the text parses
    # to, with the same error when it is malformed.
    for doc in [
        '"é"',
        '"a\\né\\u00e9"',
        '["é","a\\nb",{"ké":1.5,"k\\n":[true,null,"日本語"]}]',
        '{"a":{"b":["🔥",{"c":"\\ud83d\\ude00"}]},"é":[]}',
        '[ 1 , -2.5e3 , "x" ]',
        "12",
        "[null]",
        "[]",
        "{}",
    ]:
        var want = to_json(from_json[Value](doc))
        var o = from_json[Loose[ImmAnyOrigin]]('{"any":' + doc + ',"name":"é"}')
        assert_equal(to_json(o.any.value()), want, doc)
        assert_equal(o.name.value(), "é", doc)
        var last = from_json[Loose[ImmAnyOrigin]]('{"any":' + doc + "}")
        assert_equal(to_json(last.any.value()), want, doc)
        var l = from_json[List[Value]]("[" + doc + "," + doc + "]")
        assert_equal(to_json(l[0]), want, doc)
        assert_equal(to_json(l[1]), want, doc)
        assert_equal(
            to_json(from_json[Dict[String, Value]]('{"k":' + doc + "}")["k"]),
            want,
        )
    for doc in [
        "[1,]",
        '{"a":}',
        '{"a" 1}',
        '["a\\x"]',
        '["a\\uD800"]',
        "[tru]",
        "[01]",
        '["a\tb"]',
        "[1 2]",
        '["a"',
        '{"a":[1,{"b":"c',
        "[1]x",
    ]:
        var want = _failure_of[Value](doc)
        assert_equal(want.kind, "InvalidValue", doc)
        var got = _failure_of[List[Value]]("[" + doc)
        assert_equal(got.kind, "InvalidValue", doc)
        if not doc.endswith("x"):
            # Nothing follows the value: the same text, so the same error.
            assert_equal(
                _failure_of[List[Value]]("[" + doc).message,
                _failure_of[Value]("[" + doc).message,
                doc,
            )


def test_value_field_utf8_at_every_position() raises:
    # Bytes that are not UTF-8 anywhere in a `Value` field -- a string, a
    # key, behind an escape (where the string is decoded), nested, between
    # tokens -- are the error, whatever else is wrong with the value.
    comptime T = Loose[ImmAnyOrigin]
    var bad: List[List[Byte]] = [[0xFF], [0xC3], [0xC0, 0x80]]
    for n in range(0, 41):
        var xs = String("x") * n
        for parts in [
            ['{"any":"' + xs, '"}'],
            ['{"any":"' + xs, '","name":"a"}'],
            ['{"any":"\\n' + xs, '"}'],
            ['{"any":"' + xs, '\\n"}'],
            ['{"any":{"' + xs, '":1}}'],
            ['{"any":{"\\t' + xs, '":1}}'],
            ['{"any":[1,[2,{"k":["' + xs, '"]}]]}'],
            ['{"any":[1,[2,{"k":["a\\u00e9' + xs, '"]}]]}'],
            ['{"any":[1,' + xs.replace("x", " "), "2]}"],
            ['{"any":["' + xs + '"],"name":"', '"}'],
            ['{"any":["' + xs + '"],"zz":["\\n', '"]}'],
            ['{"any":["' + xs + '" 1', '"]}'],
            ['{"any":["' + xs + "\\x", '"]}'],
            ['{"any":["' + xs, ""],
        ]:
            for b in bad:
                var s = _joined(parts[0], b, parts[1])
                assert_equal(_message_of[T](s), _BAD_UTF8, parts[0])
        for parts in [
            ['["' + xs, '"]'],
            ['["\\n' + xs, '"]'],
            ['[{"' + xs, '":"' + xs + '"}]'],
            ['[1,"' + xs + '","\\u00e9', '"]'],
        ]:
            for b in bad:
                var s = _joined(parts[0], b, parts[1])
                assert_equal(_message_of[List[Value]](s), _BAD_UTF8, parts[0])
                var d = _joined('{"k":' + parts[0], b, parts[1] + "}")
                assert_equal(
                    _message_of[Dict[String, Value]](d), _BAD_UTF8, parts[0]
                )
            var good = parts[0] + "é" + parts[1]
            assert_equal(
                to_json(from_json[List[Value]](good)),
                to_json(from_json[Value](good)),
                good,
            )


def test_value_field_input_ends_at_every_byte() raises:
    # The parse runs before the check, so the input may end anywhere in
    # the value: an error either way, and the UTF-8 one when bytes that
    # are not UTF-8 came first.
    comptime T = Loose[ImmAnyOrigin]
    var s = String(
        '{"any":["é","a\\nb",{"k":1.5,"q":[true,null]}],"raw":"é","name":"x"}'
    )
    assert_equal(_message_of[T](List[Byte](s.as_bytes())), "accepted")
    for n in range(s.byte_length()):
        var cut = List[Byte](s.as_bytes()[0:n])
        var f = _failure_of[T](StringSpan(unsafe_from_utf8=Span(cut)))
        assert_equal(f.kind, "InvalidValue", String(n))
        if n >= 8:
            var broken = List[Byte](s.as_bytes()[0:8])
            broken.append(0xFF)
            broken.extend(s.as_bytes()[8:n])
            assert_equal(_message_of[T](broken), _BAD_UTF8, String(n))


def _as_value(bytes: List[Byte]) raises -> String:
    """`bytes` read by the `Value` parser: the string it holds after an
    `=`, or the error after a `!`."""
    try:
        var v = from_json[Value](StringSpan(unsafe_from_utf8=Span(bytes)))
        match v:
            case .string(ref s):
                return "=" + s
            case _:
                return "?"
    except e:
        return "!" + e.message


def _typed_string(bytes: List[Byte]) -> String:
    try:
        return "=" + from_json[String](StringSpan(unsafe_from_utf8=Span(bytes)))
    except e:
        return "!" + e.message


def _as_string(bytes: List[Byte]) raises -> String:
    """`_as_value`, by the typed parser: alone and with input after it (so
    the wide loads have their bytes), and a string that reads also as the
    elements of a list and as a field behind whitespace."""
    var got = _typed_string(bytes)
    var shown = String(StringSpan(unsafe_from_utf8=Span(bytes)))
    var padded = bytes.copy()
    padded.extend(_PAD.as_bytes())
    padded.extend(_PAD.as_bytes())
    assert_equal(_typed_string(padded), got, shown)
    if got.startswith("!"):
        return got^
    var listed = _joined("[ ", bytes, " ,\n    ")
    listed.extend(Span(bytes))
    listed.extend("]".as_bytes())
    var l = from_json[List[String]](StringSpan(unsafe_from_utf8=Span(listed)))
    assert_equal(len(l), 2, shown)
    assert_equal("=" + l[0], got, shown)
    assert_equal("=" + l[1], got, shown)
    var field = _joined('{"id":1, "name" :\t', bytes, ' , "ok":true}')
    var r = from_json[Rec](StringSpan(unsafe_from_utf8=Span(field)))
    assert_equal("=" + r.name, got, shown)
    return got^


def test_string_values_match_value() raises:
    var special: List[List[Byte]] = [
        [],
        [0x7F],
        [0x20],
        [0x5C, 0x6E],
        [0x5C, 0x22],
        [0x5C, 0x75, 0x30, 0x30, 0x65, 0x39],
        [0x5C, 0x78],
        [0x5C],
        [0x09],
        [0x00],
        [0x1F],
        [0xC3, 0xA9],
        [0xE6, 0x97, 0xA5],
        [0xF0, 0x9F, 0x94, 0xA5],
        [0xC3],
        [0xFF],
        [0x80],
        [0xED, 0xA0, 0x80],
    ]
    for n in range(0, 36):
        for i in range(0, n + 1):
            for sp in special:
                var bytes = _joined(
                    String('"') + String("x") * i,
                    sp,
                    String("y") * (n - i) + '"',
                )
                assert_equal(_as_string(bytes), _as_value(bytes))


def test_plain_strings_of_every_length() raises:
    # Each byte differs from its neighbours, so a chunk copied to the wrong
    # place, or twice, shows: through the 16-byte load, the scan's chunks
    # and the copy's 16- and 32-byte moves, with input after the string and
    # as the input's last bytes.
    for n in range(0, 200):
        var want = String("")
        for k in range(n):
            want += chr(35 + (k * 7 + n) % 57)
        var tok = '"' + want + '"'
        assert_equal(from_json[String](tok), want)
        assert_equal(from_json[String](tok + _PAD + _PAD), want)
        var l = from_json[List[String]]("[" + tok + ", " + tok + "]")
        assert_equal(l[0], want)
        assert_equal(l[1], want)


def test_string_value_input_ends_at_every_byte() raises:
    for tok in [
        '"0123456789abcde"',
        '"0123456789abcdef"',
        '"0123456789abcdef0123456789abcdef0123"',
        '"0123456789é"',
        '"0123456789abcdefé日本語0123456789abcdefg"',
        '"01234\\n56789abcdef"',
    ]:
        for n in range(tok.byte_length()):
            var cut = List[Byte](tok.as_bytes()[0:n])
            var want = _as_value(cut)
            assert_true(want.startswith("!"), tok)
            assert_equal(_typed_string(cut), want, tok)
        var whole = List[Byte](tok.as_bytes())
        assert_equal(_as_string(whole), _as_value(whole), tok)


def _map_of(n: Int, at: Int = -1, key: String = "") -> String:
    """`{"k0":0,...}` with `n` members; member `at` gets `key`, a quoted
    JSON string, in place of its own."""
    var s = String("{")
    for i in range(n):
        if i > 0:
            s += ","
        s += key if i == at else String('"k', i, '"')
        s += String(":", i)
    return s + "}"


def test_key_hashes() raises:
    # A hash is reported once it has been added, and not before, whether it
    # is among the first eight, in the table, or added while the table
    # grows. Hashes that share a table slot stay apart: which do depends
    # on where the table is, but a table this full has hundreds.
    var seen = _KeyHashes()
    for i in range(1, 3000):
        var h = UInt64(i) * 0x9E3779B97F4A7C15
        assert_true(not seen.add(h), String(i))
        assert_true(not seen.add(h + (1 << 40)), String(i))
        assert_true(seen.add(h), String(i))
        if i % 97 == 0:
            for j in range(1, i + 1):
                var e = UInt64(j) * 0x9E3779B97F4A7C15
                assert_true(seen.add(e), String(j))
                assert_true(seen.add(e + (1 << 40)), String(j))
    # Only the top half of the first eight is kept, and bit 0 of none:
    # hashes that differ there alone are a repeat to re-read, never a miss.
    for filled in [0, 7, 8, 40]:
        var low = _KeyHashes()
        for i in range(filled):
            assert_true(not low.add(UInt64(i + 1) << 50))
        assert_true(not low.add(6 << 40))
        assert_true(low.add((6 << 40) + 1))
        assert_true(low.add(6 << 40))
        assert_true(not low.add(8 << 40))
        assert_true(low.add(8 << 40))


def test_key_hashes_chosen_to_share_a_slot() raises:
    # Keys can be chosen for their hashes, so these are: alike in every bit
    # a slot could simply be cut from, or in the top bits once multiplied
    # by a constant. The slot is taken with a multiplier that no input
    # knows, so they spread all the same: no run of full slots, which is
    # what a probe walks, is long.
    comptime K = 0x9E3779B97F4A7C15
    comptime K_INVERSE = 0xF1DE83E19937733D
    assert_equal(UInt64(K) * K_INVERSE, 1)
    for by in [UInt64(1) << 27, UInt64(K_INVERSE)]:
        var seen = _KeyHashes()
        for i in range(1, 20000):
            _ = seen.add(UInt64(i) * by)
        var run = 0
        var longest = 0
        for slot in seen.table:
            run = run + 1 if slot != 0 else 0
            longest = max(longest, run)
        assert_true(longest < 200, String(longest))


def test_map_duplicate_at_every_position() raises:
    # 8 keys fill the stack slots, the 9th is the first in the table and
    # the 25th the first after it grows.
    for n in [1, 2, 7, 8, 9, 10, 16, 17, 24, 25, 26, 41]:
        var d = from_json[Dict[String, Int]](_map_of(n))
        assert_equal(len(d), n)
        for i in range(n):
            assert_equal(d[String("k", i)], i)
        for j in range(1, n):
            for i in range(j):
                var s = _map_of(n, j, String('"k', i, '"'))
                var f = _failure_of[Dict[String, Int]](s)
                assert_equal(f.kind, "DuplicateField", s)
                assert_equal(f.message, String("Duplicate key: k", i), s)
            # Keys that almost match an earlier one are not duplicates.
            for near in ['"k"', '"K0"', '"k0 "', '"k00"', '""', '"k\\\\u0030"']:
                assert_equal(
                    len(from_json[Dict[String, Int]](_map_of(n, j, near))), n
                )


def test_map_keys_that_share_a_hash_are_not_duplicates() raises:
    # The first eight keys are known by the top half of their hash, which
    # the keys of each pair share (the last pair but for its lowest bit,
    # which is not kept). The second key sends the parser back to the
    # first, and the first is a different key.
    comptime T = Dict[String, Int]
    for pair in [
        ["nuidtw", "cmuc"],
        ["tnj", "ttrbnvlgf"],
        ["yxyjybyhfkwbevfm", "egsawkeoyjameqoo"],
        ["yin", "dsfrnlotcxg"],
    ]:
        var a = pair[0]
        var b = pair[1]
        var ha = _key_hash(a.as_bytes().unsafe_ptr(), a.byte_length())
        var hb = _key_hash(b.as_bytes().unsafe_ptr(), b.byte_length())
        assert_equal((ha >> 32) | 1, (hb >> 32) | 1, "find new pairs")
        var qa = String('"', a, '"')
        var qb = String('"', b, '"')
        for s in [
            String("{", qa, ":1,", qb, ":2}"),
            String("{", qb, ":2,", qa, ":1}"),
            String('{"x":0,', qa, ':1,"y":3,', qb, ":2}"),
        ]:
            var d = from_json[T](s)
            assert_equal(d[a], 1, s)
            assert_equal(d[b], 2, s)
        # The way back to the first key is past values of every kind.
        var s = String("{", qa, ':[{"', a, '":"}"}],"y":{},', qb, ":2}")
        assert_equal(len(from_json[Dict[String, Value]](s)), 3, s)
        # A real repeat after the false one is still one.
        for name in [a, b]:
            var dup = String("{", qa, ":1,", qb, ':2,"', name, '":3}')
            var f = _failure_of[T](dup)
            assert_equal(f.kind, "DuplicateField", dup)
            assert_equal(f.message, String("Duplicate key: ", name), dup)


def test_key_hash_reads_every_byte() raises:
    # A key's last bytes are hashed as words that overlap: every length
    # takes a different mix of them. A hash that skipped a byte would
    # still be right, and would send keys that differ there alone back
    # through the input every time.
    var bytes = List[Byte]()
    for i in range(41):
        bytes.append(Byte(33 + i))
    for n in range(41):
        var h = _key_hash(bytes.unsafe_ptr(), n)
        if n > 0:
            assert_true(h != _key_hash(bytes.unsafe_ptr(), n - 1), String(n))
        for i in range(n):
            bytes[i] ^= 1
            assert_true(
                h != _key_hash(bytes.unsafe_ptr(), n), String(n, " ", i)
            )
            bytes[i] ^= 1
        # The same bytes somewhere else are the same key.
        var copy = List[Byte](bytes[0:n])
        assert_equal(_key_hash(copy.unsafe_ptr(), n), h, String(n))


def test_map_duplicate_key_of_every_length() raises:
    # Short keys are stored in the `String` itself and long ones on the
    # heap; a repeat is one whichever, and however either is spelled.
    comptime T = Dict[String, Int]
    var name = String("")
    for n in range(41):
        var plain = String('"', name, '"')
        var s = String('{"x":0,', plain, ':1,"y":2,', plain, ":3}")
        var f = _failure_of[T](s)
        assert_equal(f.kind, "DuplicateField", s)
        assert_equal(f.message, String("Duplicate key: ", name), s)
        if n > 0:
            # One spelling with an escape, before the plain one and after.
            var first = name.as_bytes()[0]
            var esc = String('"\\u00', hex(Int(first))[byte=2:])
            esc += String(name[byte=1:], '"')
            for pair in [[plain, esc], [esc, plain], [esc, esc]]:
                s = String("{", pair[0], ':1,"y":2,', pair[1], ":3}")
                f = _failure_of[T](s)
                assert_equal(f.kind, "DuplicateField", s)
                assert_equal(f.message, String("Duplicate key: ", name), s)
            # A key that differs in its last byte, or is one byte short.
            var near = String('"', name[byte = 0 : n - 1], '~"')
            var short = String('"', name[byte = 0 : n - 1], '"')
            s = String("{", plain, ":1,", near, ":2,", short, ":3}")
            assert_equal(len(from_json[T](s)), 3, s)
        name += chr(97 + n % 26)


def test_map_keys_at_compile_time() raises:
    # Keys of each length the hash reads differently, in the interpreter.
    comptime d = try_from_json[Dict[String, Int]](
        '{"a":1,"abc":3,"abcd":4,"abcdefg":7,"abcdefgh":8,"abcdefghi":9,'
        '"abcdefghijklmnopq":17}'
    )
    comptime assert Bool(d)
    var m = materialize[d.value()]()
    assert_equal(len(m), 7)
    assert_equal(m["abc"], 3)
    assert_equal(m["abcdefghijklmnopq"], 17)
    comptime dup = try_from_json[Dict[String, Int]](
        '{"abcd":4,"abc":3,"abcd":5}'
    )
    comptime assert not Bool(dup)


def test_map_duplicate_spelled_with_escapes() raises:
    # The decoded key is what repeats: `"\u006b3"` is `"k3"`.
    for n in [5, 8, 9, 30]:
        for j in range(4, n):
            for esc in ['"\\u006b3"', '"k\\u0033"', '"\\u006B\\u0033"']:
                var s = _map_of(n, j, esc)
                var f = _failure_of[Dict[String, Int]](s)
                assert_equal(f.kind, "DuplicateField", s)
                assert_equal(f.message, "Duplicate key: k3", s)
        # The escaped spelling first, the plain one after.
        var s = _map_of(n, 0, '"\\u006b4"')
        var f = _failure_of[Dict[String, Int]](s)
        assert_equal(f.message, "Duplicate key: k4", s)


def test_large_map_has_no_false_duplicate() raises:
    var d = from_json[Dict[String, Int]](_map_of(5000))
    assert_equal(len(d), 5000)
    assert_equal(d["k4999"], 4999)
    for j in [8, 9, 2500, 4999]:
        for i in [0, 7, j - 1]:
            var s = _map_of(5000, j, String('"k', i, '"'))
            var f = _failure_of[Dict[String, Int]](s)
            assert_equal(f.message, String("Duplicate key: k", i))


def test_nested_maps_track_their_own_keys() raises:
    # The same keys in a parent, a child and a sibling are not repeats.
    var inner = _map_of(12)
    var s = String('{"k0":', inner, ',"k1":', inner, ',"k2":', inner, "}")
    var d = from_json[Dict[String, Dict[String, Int]]](s)
    assert_equal(len(d), 3)
    assert_equal(len(d["k2"]), 12)
    var bad = String(
        '{"k0":', inner, ',"k1":', _map_of(12, 11, '"k9"'), ',"k2":', inner, "}"
    )
    var f = _failure_of[Dict[String, Dict[String, Int]]](bad)
    assert_equal(f.message, "Duplicate key: k9")
    # A repeat in the parent, found past values that are objects.
    var outer = String('{"k0":', inner, ',"k1":', inner, ',"k0":', inner, "}")
    f = _failure_of[Dict[String, Dict[String, Int]]](outer)
    assert_equal(f.message, "Duplicate key: k0")


def test_map_duplicates_allowed_take_the_last() raises:
    comptime lenient = ParseOptions(
        strict_mode=StrictOptions.ALLOW_DUPLICATE_KEYS
    )
    for n in [2, 9, 30]:
        var s = _map_of(n, n - 1, '"k0"')
        var d = from_json[Dict[String, Int], lenient](s)
        assert_equal(len(d), n - 1)
        assert_equal(d["k0"], n - 1)


def test_map_input_ends_at_every_byte() raises:
    # A cut-short map is malformed, never a duplicate: the repeated key is
    # only reported once it has been read whole.
    var s = _map_of(20, 19, '"k3"')
    comptime T = Dict[String, Int]
    assert_equal(_failure_of[T](s).kind, "DuplicateField")
    var whole = s.byte_length() - String('"k3":19}').byte_length()
    for n in range(s.byte_length()):
        var cut = List[Byte](s.as_bytes()[0:n])
        var f = _failure_of[T](StringSpan(unsafe_from_utf8=Span(cut)))
        var want = "DuplicateField" if n >= whole + 4 else "InvalidValue"
        assert_equal(f.kind, want, String(n))


# --- closing brackets --------------------------------------------------------


enum _Container:
    case seq
    case map
    case fields


def _ended_after(
    kind: _Container, n: Int, wire: String
) raises DeserializationError -> Int:
    """Reads `n` members of the array or object `wire` and ends it, without
    asking whether an `n + 1`th follows: the bytes left after it."""
    var c = EmberJsonCursor(wire)
    var d = EmberJsonDeserializer(c=Pointer(to=c))
    match kind:
        case .seq:
            var st = d.begin_seq()
            for _ in range(n):
                _ = st.has_next()
                _ = st.expect_element[Int]()
            st.end()
            return st.c[].p.data.dist()
        case .map:
            var st = d.begin_map()
            for _ in range(n):
                _ = st.has_next()
                _ = st.expect_key[String]()
                _ = st.expect_value[Int]()
            st.end()
            return st.c[].p.data.dist()
        case .fields:
            var st = d.begin_struct[Pairs]()
            for _ in range(n):
                _ = st.expect_field_index[Pairs]()
                _ = st.expect_field_value[Int]()
            st.end()
            return st.c[].p.data.dist()


def _ended(kind: _Container, n: Int, wire: String) raises -> String:
    """`_ended_after` as text: the bytes left, or the error's message."""
    try:
        return String("left ", _ended_after(kind, n, wire))
    except e:
        return e.message


def test_close_is_left_for_end() raises:
    # Array: the `has_next` that finds no element moves nothing; `end`
    # takes the `]` and its level.
    var wire = String("[1 , 2 ] x")
    var c = EmberJsonCursor(wire)
    var d = EmberJsonDeserializer(c=Pointer(to=c))
    var seq = d.begin_seq()
    assert_true(seq.has_next())
    assert_equal(seq.expect_element[Int](), 1)
    assert_true(seq.has_next())
    assert_equal(seq.expect_element[Int](), 2)
    assert_false(seq.has_next())
    assert_equal(seq.c[].p.data.dist(), 3)
    assert_equal(seq.c[].p.depth, 1)
    seq.end()
    assert_equal(seq.c[].p.data.dist(), 2)
    assert_equal(seq.c[].p.depth, 0)

    # Object read as a map.
    var wire2 = String('{"a":1\n}!')
    var c2 = EmberJsonCursor(wire2)
    var d2 = EmberJsonDeserializer(c=Pointer(to=c2))
    var m = d2.begin_map()
    assert_true(m.has_next())
    assert_equal(m.expect_key[String](), "a")
    assert_equal(m.expect_value[Int](), 1)
    assert_false(m.has_next())
    assert_equal(m.c[].p.data.dist(), 2)
    assert_equal(m.c[].p.depth, 1)
    m.end()
    assert_equal(m.c[].p.data.dist(), 1)
    assert_equal(m.c[].p.depth, 0)

    # Object read as a struct, by a guessed key and by a scanned one.
    for wire3 in [String('{"ab":1}!'), String('{"cd":1 }!')]:
        var c3 = EmberJsonCursor(wire3)
        var d3 = EmberJsonDeserializer(c=Pointer(to=c3))
        var st = d3.begin_struct[Pairs]()
        assert_true(Bool(st.expect_field_index[Pairs]()))
        assert_equal(st.expect_field_value[Int](), 1)
        assert_false(Bool(st.expect_field_index[Pairs]()))
        assert_equal(st.c[].p.data.dist(), 2)
        assert_equal(st.c[].p.depth, 1)
        st.end()
        assert_equal(st.c[].p.data.dist(), 1)
        assert_equal(st.c[].p.depth, 0)


def test_end_before_the_close_was_met() raises:
    # The bracket is right there, behind whitespace, or the container is
    # empty: `end` consumes it.
    assert_equal(_ended(.seq, 2, "[1,2]"), "left 0")
    assert_equal(_ended(.seq, 2, "[1,2 ] "), "left 1")
    assert_equal(_ended(.seq, 0, "[]"), "left 0")
    assert_equal(_ended(.map, 2, '{"a":1,"b":2}'), "left 0")
    assert_equal(_ended(.map, 0, "{ }x"), "left 1")
    assert_equal(_ended(.fields, 2, '{"ab":1,"cd":2}'), "left 0")
    assert_equal(_ended(.fields, 1, '{"ef":1\n}'), "left 0")
    assert_equal(_ended(.fields, 0, "{}"), "left 0")
    # Anything else there is what it always was: more members, the other
    # bracket, the end of the input.
    assert_equal(_ended(.seq, 1, "[1,2]"), "Expected ',' or ']', received: ','")
    assert_equal(_ended(.seq, 0, "[1]"), "Expected ',' or ']', received: '1'")
    assert_equal(_ended(.seq, 2, "[1,2}"), "Expected ',' or ']', received: '}'")
    assert_equal(_ended(.seq, 2, "[1,2"), "Unexpected EOF")
    assert_equal(_ended(.seq, 2, "[1,2 "), "Unexpected EOF")
    assert_equal(
        _ended(.map, 1, '{"a":1,"b":2}'), "Expected ',' or '}', received: ','"
    )
    assert_equal(
        _ended(.map, 1, '{"a":1]'), "Expected ',' or '}', received: ']'"
    )
    assert_equal(_ended(.map, 1, '{"a":1'), "Unexpected EOF")
    assert_equal(
        _ended(.fields, 1, '{"ab":1,"cd":2}'),
        "Expected ',' or '}', received: ','",
    )
    assert_equal(
        _ended(.fields, 1, '{"ab":1]'), "Expected ',' or '}', received: ']'"
    )
    assert_equal(_ended(.fields, 1, '{"ab":1'), "Unexpected EOF")


# Readers that ask for a next member once more after being told there is
# none.
@fieldwise_init
struct AsksTwice(Deserializable, Movable):
    var n: Int
    var again: Bool

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        var st = d.begin_seq()
        var n = 0
        while st.has_next():
            _ = st.expect_element[Int]()
            n += 1
        var again = st.has_next()
        st.end()
        return Self(n, again)


@fieldwise_init
struct AsksFieldsTwice(Deserializable, Movable):
    var n: Int
    var again: Bool

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        var st = d.begin_struct[Pairs]()
        var n = 0
        while st.expect_field_index[Pairs]():
            _ = st.expect_field_value[Int]()
            n += 1
        var again = Bool(st.expect_field_index[Pairs]())
        st.end()
        return Self(n, again)


def test_asked_again_after_the_close() raises:
    # The second answer is the first: nothing of the parent's is read.
    comptime A = AsksTwice
    comptime F = AsksFieldsTwice
    for s in ["[1,2]", "[]", "[ 1 ] "]:
        assert_false(from_json[A](s).again, s)
    assert_equal(from_json[A]("[1,2]").n, 2)
    var nested = from_json[List[List[A]]]("[[[1],[]],[[2,3]]]")
    assert_equal(nested[1][0].n, 2)
    assert_false(nested[0][1].again)
    for s in ['{"ab":1,"cd":2}', "{}", '{"ef":1 } ']:
        assert_false(from_json[F](s).again, s)
    assert_equal(from_json[List[F]]('[{"ab":1},{"cd":2,"ef":3}]')[1].n, 2)
    assert_equal(len(from_json[Dict[String, F]]('{"x":{"ab":1},"ab":{}}')), 2)
    # Nor is a bracket the parent does not have.
    comptime TRAILING = "Expected end of input, received trailing content: "
    assert_equal(_failure_of[A]("[]]").message, TRAILING + "]")
    assert_equal(_failure_of[List[A]]("[[1]]]").message, TRAILING + "]")
    assert_equal(_failure_of[F]('{"ab":1}}').message, TRAILING + "}")
    assert_equal(_failure_of[List[F]]("[{}]]").message, TRAILING + "]")


# A reader that is told there is no next element and reads one anyway.
@fieldwise_init
struct ReadsAnyway(Deserializable, Movable):
    var n: Int

    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        var st = d.begin_seq()
        var n = 0
        while st.has_next():
            n += st.expect_element[Int]()
        n += st.expect_element[Int]()
        st.end()
        return Self(n)


def test_read_after_the_last_element() raises:
    # It meets its own `]`, never the parent's next token: `[[1]2]` is not
    # read as a 1 and a 2.
    comptime R = ReadsAnyway
    assert_equal(_failure_of[R]("[1]").message, "Invalid JSON value: ']'")
    assert_equal(
        _failure_of[List[R]]("[[1]2]").message, "Invalid JSON value: ']'"
    )
    assert_equal(
        _failure_of[List[R]]("[[1],2]").message, "Invalid JSON value: ']'"
    )


@fieldwise_init
struct Lone(Defaultable, Movable):
    var id: Int

    def __init__(out self):
        self.id = 0


def test_each_close_leaves_one_level() raises:
    # Siblings reuse the level the one before them left; a level left
    # twice would let the last of them nest one deeper than the limit.
    comptime D2 = ParseOptions(max_depth=2)
    comptime D3 = ParseOptions(max_depth=3)
    comptime LL = List[List[Int]]
    assert_equal(len(from_json[LL, D2]("[[1],[2],[],[3]]")), 4)
    comptime Deeper = Tuple[List[Int], List[Int], LL]
    assert_equal(
        _failure_of[Deeper, D2]("[[1],[2],[[3]]]").message,
        "Exceeded maximum nesting depth",
    )
    assert_equal(len(from_json[Deeper, D3]("[[1],[2],[[3]]]")[2]), 1)
    comptime DL = Dict[String, List[Int]]
    assert_equal(len(from_json[DL, D2]('{"a":[1],"b":[],"c":[2]}')), 3)
    comptime LD = List[Dict[String, Int]]
    assert_equal(len(from_json[LD, D2]('[{"a":1},{},{"b":2}]')), 3)
    comptime LP = List[Pairs]
    assert_equal(
        len(
            from_json[LP, D2]('[{"ab":1,"cd":2,"ef":3},{"ef":1,"cd":2,"ab":3}]')
        ),
        2,
    )
    comptime LT = List[Tuple[Int, Int]]
    assert_equal(len(from_json[LT, D2]("[[1,2],[3,4],[5,6]]")), 3)
    comptime LV = List[Variant[Bool, String]]
    assert_equal(len(from_json[LV, D2]('[{"Bool":true},{"String":"x"}]')), 2)
    # The same inside a skipped value, which counts on the same depth.
    assert_equal(
        from_json[Lone, D3]('{"x":[[1],[2],[]],"y":[{"z":1},{}],"id":7}').id, 7
    )
    assert_equal(
        _failure_of[Lone, D3]('{"x":[[1],[2]],"y":[[[3]]],"id":7}').message,
        "Exceeded maximum nesting depth",
    )
    assert_equal(
        _failure_of[Lone, D3](
            '{"x":[{"a":1},{}],"y":[{"z":[3]}],"id":7}'
        ).message,
        "Exceeded maximum nesting depth",
    )


def test_what_follows_a_close() raises:
    # Checks that run after the bracket was consumed report what they
    # always did, ahead of anything behind the bracket.
    assert_equal(_failure_of[Rec]('{"id":1}').kind, "MissingField")
    assert_equal(_failure_of[Rec]('{"id":1}x').kind, "MissingField")
    assert_equal(_failure_of[Rec]("{}").kind, "MissingField")
    assert_equal(
        _failure_of[Pairs]('{"ab":1,"cd":2,"ef":3}x').message,
        "Expected end of input, received trailing content: x",
    )
    assert_equal(
        _failure_of[List[Int]]("[1,2]]").message,
        "Expected end of input, received trailing content: ]",
    )
    assert_equal(
        _failure_of[Dict[String, Int]]('{"a":1}}').message,
        "Expected end of input, received trailing content: }",
    )
    assert_equal(len(from_json[List[List[Int]]]("[[1 ] , [ ]\n]\n ")), 2)
    # A tuple or an enum that goes on past its last member.
    comptime T2 = Tuple[Int, Int]
    assert_equal(from_json[T2]("[1,2 ]")[1], 2)
    assert_equal(
        _failure_of[T2]("[1,2,3]").message, "Expected an array of 2 elements"
    )
    assert_equal(_failure_of[T2]("[1,2").message, "Unexpected EOF")
    assert_equal(
        _failure_of[T2]("[1,2}").message, "Expected ',' or ']', received: '}'"
    )
    comptime E = Variant[Bool, String]
    assert_true(from_json[E]('{"Bool":true }')[Bool])
    assert_equal(
        _failure_of[E]('{"Bool":true,"String":"x"}').message,
        "Expected an object with a single key (an enum tag)",
    )
    assert_equal(_failure_of[E]('{"Bool":true').message, "Unexpected EOF")


def test_trailing_comma_before_a_close() raises:
    comptime TC = ParseOptions(strict_mode=StrictOptions.ALLOW_TRAILING_COMMA)
    assert_equal(len(from_json[List[List[Int]], TC]("[[1,],[2 , ],]")), 2)
    assert_equal(len(from_json[Dict[String, List[Int]], TC]('{"a":[1,],}')), 1)
    assert_equal(
        from_json[List[Pairs], TC]('[{"ab":1,"cd":2,"ef":3,},]')[0].ef, 3
    )
    assert_equal(from_json[Lone, TC]('{"x":[1,{"y":2,},],"id":7,}').id, 7)
    comptime LI = List[Int]
    assert_equal(_failure_of[LI]("[1,]").message, "Illegal trailing comma")
    assert_equal(_failure_of[LI, TC]("[1,,]").kind, "InvalidValue")
    assert_equal(_failure_of[LI, TC]("[,]").kind, "InvalidValue")
    assert_equal(
        _failure_of[Pairs]('{"ab":1,"cd":2,"ef":3,}').message,
        "Illegal trailing comma",
    )
    assert_equal(
        _failure_of[Lone]('{"x":[1,],"id":7}').message, "Illegal trailing comma"
    )
    assert_equal(
        _failure_of[Lone]('{"x":{"y":1,},"id":7}').message,
        "Illegal trailing comma",
    )


def test_nested_input_ends_at_every_byte() raises:
    # Every proper prefix is an error, wherever it ends: before a close,
    # on one, between two.
    comptime T = List[Dict[String, List[Pairs]]]
    var s = String(
        '[{"a":[{"ab":1,"cd":2,"ef":3},{"ef":1,"cd":2,"ab":3}],"b":[]},{},'
        '{"c" : [ { "ab" : 1 , "cd" : 2 , "ef" : 3 } ] } ]'
    )
    assert_equal(len(from_json[T](s)), 3)
    for n in range(s.byte_length()):
        var cut = StringSpan(unsafe_from_utf8=s.as_bytes()[0:n])
        assert_equal(_failure_of[T](cut).kind, "InvalidValue", String(cut))
    # The same through a skip, which closes its own containers.
    var k = String('{"x":[{"a":[1,{}],"b":{}},[]],"id":7}')
    assert_equal(from_json[Lone](k).id, 7)
    for n in range(k.byte_length()):
        var cut = StringSpan(unsafe_from_utf8=k.as_bytes()[0:n])
        assert_equal(_failure_of[Lone](cut).kind, "InvalidValue", String(cut))


def _far_and_near[T: Movable & Deinitable](s: String) raises -> _Failure:
    """How `s` fails as a `T`, the same when it ends the input and when 32
    bytes of whitespace follow it."""
    var near = _failure_of[T](s)
    var far = _failure_of[T](s + _PAD + _PAD)
    assert_equal(far.kind, near.kind, s)
    assert_equal(far.message, near.message, s)
    return near^


def test_short_integers_in_every_context() raises:
    # Each sign and count of digits, after each kind of whitespace, as a
    # root, an element, a field and a map's value.
    for ws in ["", " ", "  ", "\t", "\n", " \n ", "\r\n    "]:
        var want = 0
        var digits = String()
        for n in range(1, 10):
            digits += String(n)
            want = want * 10 + n
            for neg in [False, True]:
                var s = String("-") + digits if neg else digits.copy()
                var w = -want if neg else want
                for pad in ["", _PAD]:
                    assert_equal(from_json[Int](ws + s + pad), w, s)
                    var l = from_json[List[Int]](
                        "[" + ws + s + "," + ws + s + ws + "," + s + "]" + pad
                    )
                    assert_equal(len(l), 3, s)
                    for i in range(3):
                        assert_equal(l[i], w, s)
                    _check_rec(
                        '{"id":' + ws + s + ',"name":"x","ok":true}' + pad,
                        w,
                        "x",
                        True,
                    )
                    var m = from_json[Dict[String, Int]](
                        '{"a":' + ws + s + ',"b":' + ws + s + "}" + pad
                    )
                    assert_equal(m["a"], w, s)
                    assert_equal(m["b"], w, s)
    var l = from_json[List[Int]](
        "[1,-2,3,-4,-5,6,0,-0,-1234567,1234567,-12345678,12345678,-9,9]"
    )
    var want: List[Int] = [
        1,
        -2,
        3,
        -4,
        -5,
        6,
        0,
        0,
        -1234567,
        1234567,
        -12345678,
        12345678,
        -9,
        9,
    ]
    assert_equal(len(l), len(want))
    for i in range(len(want)):
        assert_equal(l[i], want[i])


def test_short_integers_that_are_malformed() raises:
    # The same error wherever the token is met, and whichever read met it.
    for s in [
        "-",
        "--1",
        "-a",
        "- 1",
        "-01",
        "-00",
        "00",
        "01",
        "0123456",
        "-0123456",
        "1a",
        "-1a",
        "1234567a",
        "1-",
        "1+",
        "+1",
        "0x1",
        "1_0",
        "1.5",
        "-1.5",
        "1e2",
        "-0.0",
        "1.",
        "-1e",
        ".5",
    ]:
        var root = _far_and_near[Int](s)
        assert_true(root.kind != "<did not raise>", s)
        for doc in [
            "[" + s + "]",
            "[" + s + ",1]",
            "[1," + s + "]",
            "[1, " + s + " ]",
            "[1,2,3,4,5,6,7,8,9," + s + ",1,2,3,4,5,6,7,8,9]",
        ]:
            assert_equal(_far_and_near[List[Int]](doc).kind, root.kind, doc)
        for doc in [
            '{"id":' + s + ',"name":"x","ok":true}',
            '{"id": ' + s + ',"name":"x","ok":true}',
            '{"id":\n  ' + s + ' ,"name":"x","ok":true}',
            '{"name":"x","ok":true,"id":' + s + "}",
        ]:
            assert_equal(_far_and_near[Rec](doc).kind, root.kind, doc)


def test_short_integers_at_each_range_end() raises:
    # Fewer than 8 digits overflow only a target of 8 or 16 bits.
    for pad in ["", _PAD]:
        var i8 = from_json[List[Int8]](String("[127,-128,0,-0,-1,99]") + pad)
        assert_equal(i8[0], 127)
        assert_equal(i8[1], -128)
        assert_equal(i8[3], 0)
        var i16 = from_json[List[Int16]](String("[32767,-32768,-1]") + pad)
        assert_equal(i16[0], 32767)
        assert_equal(i16[1], -32768)
        var u8 = from_json[List[UInt8]](String("[255,0,7]") + pad)
        assert_equal(u8[0], 255)
        var u16 = from_json[List[UInt16]](String("[65535,0]") + pad)
        assert_equal(u16[0], 65535)
        var i32 = from_json[List[Int32]](
            String("[9999999,-9999999,2147483647,-2147483648]") + pad
        )
        assert_equal(i32[0], 9999999)
        assert_equal(i32[1], -9999999)
        assert_equal(i32[2], 2147483647)
        assert_equal(i32[3], -2147483648)
        var u32 = from_json[List[UInt32]](String("[9999999,4294967295]") + pad)
        assert_equal(u32[0], 9999999)
        assert_equal(u32[1], 4294967295)
        var u64 = from_json[List[UInt64]](String("[9999999,0,-0]") + pad)
        assert_equal(u64[0], 9999999)
        assert_equal(u64[2], 0)
        var i128 = from_json[List[Int128]](
            String("[-9999999,9999999,-1]") + pad
        )
        assert_equal(i128[0], -9999999)
        assert_equal(i128[1], 9999999)
        assert_equal(i128[2], -1)
    for s in ["[128]", "[-129]", "[1234567]", "[-1234567]", "[1,999]"]:
        assert_equal(_far_and_near[List[Int8]](s).kind, "TypeMismatch", s)
    for s in ["[32768]", "[-32769]", "[9999999]", "[-9999999]"]:
        assert_equal(_far_and_near[List[Int16]](s).kind, "TypeMismatch", s)
    for s in ["[256]", "[-1]", "[1234567]"]:
        assert_equal(_far_and_near[List[UInt8]](s).kind, "TypeMismatch", s)
    for s in ["[65536]", "[-1]", "[9999999]"]:
        assert_equal(_far_and_near[List[UInt16]](s).kind, "TypeMismatch", s)
    for s in ["[-1]", "[-9999999]"]:
        assert_equal(_far_and_near[List[UInt32]](s).kind, "TypeMismatch", s)
        assert_equal(_far_and_near[List[UInt64]](s).kind, "TypeMismatch", s)
    for s in ["[2147483648]", "[-2147483649]"]:
        assert_equal(_far_and_near[List[Int32]](s).kind, "TypeMismatch", s)


def test_separators_far_from_and_near_the_end() raises:
    comptime LI = List[Int]
    comptime LS = List[String]
    comptime LL = List[List[Int]]
    comptime DI = Dict[String, Int]
    for sep in [
        ",",
        ", ",
        " ,",
        " , ",
        ",\n",
        "\n,\n  ",
        ",\t",
        ",  ",
        "\r\n,",
    ]:
        for pad in ["", _PAD]:
            assert_equal(
                len(from_json[LI]("[1" + sep + "2" + sep + "3]" + pad)), 3
            )
            assert_equal(
                len(from_json[LS]('["a"' + sep + '"b"' + sep + '"c"]' + pad)), 3
            )
            var ll = from_json[LL](
                "[[1" + sep + "2]" + sep + "[]" + sep + "[3]]"
            )
            assert_equal(len(ll), 3)
            assert_equal(len(ll[0]), 2)
            var m = from_json[DI](
                '{"a":1' + sep + '"b":2' + sep + '"c":3}' + pad
            )
            assert_equal(len(m), 3)
            _check_rec(
                '{"id":7' + sep + '"name":"x"' + sep + '"ok":true}' + pad,
                7,
                "x",
                True,
            )
            # A trailing comma, with and without whitespace behind it.
            for doc in [
                "[[1" + sep + "]]",
                "[[1,2" + sep + "]]",
                "[[1]" + sep + "]",
            ]:
                assert_equal(
                    _far_and_near[LL](doc).message,
                    "Illegal trailing comma",
                    doc,
                )
            assert_equal(
                _far_and_near[DI]('{"a":1' + sep + "}").message,
                "Illegal trailing comma",
            )
            assert_equal(
                _far_and_near[Rec](
                    '{"id":7,"name":"x","ok":true' + sep + "}"
                ).message,
                "Illegal trailing comma",
            )
    # What is no separator, or no element behind one.
    for doc in [
        "[,1]",
        "[,]",
        "[1,,2]",
        "[1, ,2]",
        "[1 2]",
        "[1;2]",
        "[1:2]",
        "[1,",
        "[1, ",
        "[1",
        "[1,2",
        "[1,]",
        "[1 ,]",
        "[1,}",
        "[1}",
        "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,]",
        "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18 19]",
        "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,,18]",
    ]:
        assert_equal(_far_and_near[LI](doc).kind, "InvalidValue", doc)
    for doc in [
        '{,"a":1}',
        '{"a":1,,"b":2}',
        '{"a":1 "b":2}',
        '{"a":1,',
        '{"a":1,}',
        '{"a":1,]',
        '{"a":1,2}',
    ]:
        assert_equal(_far_and_near[DI](doc).kind, "InvalidValue", doc)
        assert_equal(_far_and_near[Lone](doc).kind, "InvalidValue", doc)
    # With trailing commas allowed, the close behind one ends the container.
    comptime TC = ParseOptions(strict_mode=StrictOptions.ALLOW_TRAILING_COMMA)
    for pad in ["", _PAD]:
        for doc in ["[1,2,]", "[1,2, ]", "[1,2,\n]", "[1 , 2 , ]"]:
            assert_equal(len(from_json[LI, TC](doc + pad)), 2, doc)
        assert_equal(len(from_json[DI, TC]('{"a":1,"b":2,}' + pad)), 2)
        assert_equal(
            _failure_of[LI, TC](String("[1,,]") + pad).kind, "InvalidValue"
        )
        assert_equal(
            _failure_of[LI, TC](String("[,]") + pad).kind, "InvalidValue"
        )


def test_skipped_strings_of_every_length() raises:
    # A skipped string is one scan when it is plain, and one scan for each
    # run between its escapes otherwise: both must judge a document as the
    # `Value` parser does, whatever the string holds and wherever, as a
    # value and as a key, in the scan's first word, a chunk or its tail.
    var bad: List[List[Byte]] = [[0xFF], [0xC3], [0xC0, 0x80], [0x80]]
    for n in range(0, 26):
        var plain = String("x") * n
        for doc in [
            '{"u":"' + plain + '","id":7}',
            '{"' + plain + 'k":1,"id":7}',
            '{"id":7,"u":["' + plain + '"]}',
            # The string is the last thing in the input but one byte.
            '{"id":7,"u":"' + plain + '"}',
            '{"id":7,"' + plain + 'k":0}',
        ]:
            assert_equal(from_json[Lone](doc).id, 7, doc)
            assert_equal(from_json[Lone](doc + _PAD).id, 7, doc)
        for i in range(0, n + 1):
            for key in [False, True]:
                var pre = String('{"' if key else '{"u":"') + String("x") * i
                var post = String("x") * (n - i) + (
                    'k":1,"id":7}' if key else '","id":7}'
                )
                for mid in ["é", "\\n", "\\u00e9", '\\"', "\\\\", "\x7f"]:
                    var s = pre + mid + post
                    assert_equal(from_json[Lone](s).id, 7, s)
                for mid in ["\\x", "\\u12", "\t", "\n", "\x01", "\x1f", '"']:
                    var s = pre + mid + post
                    var want = _failure_of[Value](s)
                    assert_equal(want.kind, "InvalidValue", s)
                    assert_equal(_failure_of[Lone](s).message, want.message, s)
                    assert_equal(
                        _failure_of[Lone](s + _PAD).message, want.message, s
                    )
                for b in bad:
                    assert_equal(
                        _message_of[Lone](_joined(pre, b, post)),
                        _BAD_UTF8,
                        pre + post,
                    )
    # The input ends at every byte of strings of each length.
    for n in [0, 1, 7, 8, 14, 15, 16, 17, 33]:
        var doc = String('{"') + String("k") * n + '":"' + String("x") * n
        doc += '","z":["' + String("y") * n + '"],"id":7}'
        assert_equal(from_json[Lone](doc).id, 7, doc)
        for m in range(doc.byte_length()):
            var cut = StringSpan(unsafe_from_utf8=doc.as_bytes()[0:m])
            assert_equal(
                _failure_of[Lone](cut).message,
                _failure_of[Value](cut).message,
                String(cut),
            )


def test_skipped_strings_with_escapes() raises:
    # A skipped string's escapes, `\u` ones included, are checked in place;
    # only a string that fails is the `Parser`'s. Each document is
    # judged as the `Value` parser judges it, and so is each prefix of it.
    var bad: List[List[Byte]] = [[0xFF], [0xC0, 0x80]]
    for body in [
        "\\n",
        '\\n\\n\\t\\\\\\"',
        "a\\nb",
        "0123456789abcdef\\n0123456789abcdefg\\t",
        "\\\\",
        "x\\/y\\b\\f\\r",
        "\\u00e9",
        "\\n\\u00e9\\n",
        "\\ud83d\\ude00",
        "é\\né",
    ]:
        var doc = String('{"u":"') + body + '","' + body + 'k":["x' + body
        doc += '"],"id":7}'
        assert_equal(from_json[Lone](doc).id, 7, doc)
        assert_equal(from_json[Lone](doc + _PAD).id, 7, doc)
        for m in range(doc.byte_length()):
            var cut = StringSpan(unsafe_from_utf8=doc.as_bytes()[0:m])
            var got = _failure_of[Lone](cut)
            assert_equal(got.kind, "InvalidValue", doc)
            # A prefix that ends inside "é" is not UTF-8, which the
            # `Value` parser is told before it starts.
            if not body.startswith("é"):
                assert_equal(got.message, _failure_of[Value](cut).message, doc)
        for b in bad:
            for s in [
                _joined('{"u":"' + body, b, '","id":7}'),
                _joined('{"u":"', b, body + '","id":7}'),
                _joined('{"' + body, b, '":1,"id":7}'),
            ]:
                assert_equal(_message_of[Lone](s), _BAD_UTF8, body)
    for body in [
        "\\x",
        "\\",
        "a\\",
        "\\n\\x",
        "\\n\t",
        "\\n\\",
        "\\u12",
        "\\ud83d",
        "\\udc00x",
        "\\n\\ud83d",
        "\\n\\u00zz\\n",
        "\\é",
        "\\\x01",
    ]:
        for doc in [
            String('{"u":"') + body + '","id":7}',
            String('{"') + body + '":1,"id":7}',
        ]:
            var want = _failure_of[Value](doc)
            assert_equal(want.kind, "InvalidValue", doc)
            assert_equal(_failure_of[Lone](doc).message, want.message, doc)
            assert_equal(
                _failure_of[Lone](doc + _PAD).message, want.message, doc
            )


def test_indents_deeper_and_longer_than_the_memo() raises:
    # The whitespace before a token is guessed from the last run at its
    # depth, kept in a byte for each of eight depths. A document nested
    # deeper, indented further or indented unevenly is only guessed wrong.
    for width in [1, 2, 8, 9, 300]:
        for depth in [1, 8, 9, 17]:
            var doc = String('{\n"u":')
            for d in range(depth):
                doc += "[\n" + String(" ") * (width * (d + 1)) + "1,\n"
                doc += String(" ") * (width * (d + 1))
            doc += "2"
            for d in range(depth):
                doc += "\n" + String(" ") * (width * (depth - d - 1)) + "]"
            doc += ',\n\t"id" :\r\n 7\n}'
            assert_equal(from_json[Lone](doc).id, 7, doc)
            assert_equal(from_json[Value](doc)["id"], Value(7), doc)
            # Read, not skipped: the same runs at the same depths.
            var read = from_json[Dict[String, Value]](doc)
            assert_equal(read["u"], from_json[Value](doc)["u"], doc)
            for m in range(0, doc.byte_length(), 1 if width < 9 else 7):
                var cut = StringSpan(unsafe_from_utf8=doc.as_bytes()[0:m])
                assert_equal(
                    _failure_of[Lone](cut).kind, "InvalidValue", String(cut)
                )
    # Runs of other shapes between the same tokens: each is skipped,
    # whatever the run before it at its depth was.
    var runs = [
        String("\n "),
        "\n  ",
        "\n  \t",
        "\r\n  ",
        "\n",
        " \n  ",
        "\t",
        "  ",
        "\n\n  ",
        "\n   \n   ",
        String("\n") + String(" ") * 8,
        String("\n") + String(" ") * 9,
        String("\n") + String(" ") * 255,
        String("\n") + String(" ") * 256,
        String("\n") + String("\t") * 14,
        String("\n") + String("\t") * 15,
        String("\r\n") + String("\t") * 31,
        "",
    ]
    for a in runs:
        for b in runs:
            var doc = a + "{" + b + '"u"' + a + ":" + b + "[" + a + "1" + b
            doc += "," + a + "{" + b + '"k"' + b + ":" + a + "null" + b + "}"
            doc += a + "," + b + "[" + a + "]" + b + "]" + a + "," + b
            doc += '"id"' + a + ":" + b + "7" + a + "}" + b
            assert_equal(from_json[Lone](doc).id, 7, doc)
            var read = from_json[Dict[String, Value]](doc)
            assert_equal(read["u"], from_json[Value](doc)["u"], doc)


def test_a_control_byte_does_not_pass_for_whitespace() raises:
    # In the middle of a run as long as the ones before it, which is what
    # the parser guesses.
    for n in [0, 5, 14, 15, 16, 30]:
        var run = String("\n") + String("\t") * n
        for c in [0x01, 0x08, 0x0B, 0x0C, 0x0E, 0x1F]:
            var doc = "[" + run + "1," + run + "2,\n" + chr(c)
            doc += String("\t") * max(n - 1, 0) + "3]" + String(" ") * 40
            with assert_raises():
                _ = from_json[List[Int]](doc)


def test_exponents() raises:
    # The bits of the nearest double, computed outside this library: signed
    # zeros, ties, both ends of the range, and exponents past any `Int`.
    for c in [
        ("0e5", UInt64(0x0000000000000000)),
        ("-0e5", UInt64(0x8000000000000000)),
        ("0.0E-400", UInt64(0x0000000000000000)),
        ("1e0", UInt64(0x3FF0000000000000)),
        ("1E+2", UInt64(0x4059000000000000)),
        ("-1.5e10", UInt64(0xC20BF08EB0000000)),
        ("25e-1", UInt64(0x4004000000000000)),
        ("1e22", UInt64(0x4480F0CF064DD592)),
        ("1e23", UInt64(0x44B52D02C7E14AF6)),
        ("9007199254740993e0", UInt64(0x4340000000000000)),
        ("9007199254740993e1", UInt64(0x4374000000000001)),
        ("8.5e-23", UInt64(0x3B59B08E7413DD76)),
        ("9223372036854775807e-5", UInt64(0x42D4F8B588E368F1)),
        ("9999999999999999999e-19", UInt64(0x3FF0000000000000)),
        ("9999999999999999999e289", UInt64(0x7FE1CCF385EBC8A0)),
        ("1e-342", UInt64(0x0000000000000000)),
        ("1e-343", UInt64(0x0000000000000000)),
        ("1e-99999999999999999999", UInt64(0x0000000000000000)),
        ("0e99999999999999999999", UInt64(0x0000000000000000)),
        ("1e00000000000000000000005", UInt64(0x40F86A0000000000)),
        ("4.9e-324", UInt64(0x0000000000000001)),
        ("2.4703282292062327e-324", UInt64(0x0000000000000000)),
        ("2.4703282292062328e-324", UInt64(0x0000000000000001)),
        ("2.2250738585072011e-308", UInt64(0x000FFFFFFFFFFFFF)),
        ("2.2250738585072014e-308", UInt64(0x0010000000000000)),
        ("1.7976931348623157e308", UInt64(0x7FEFFFFFFFFFFFFF)),
        ("1.7976931348623158e308", UInt64(0x7FEFFFFFFFFFFFFF)),
        ("12345678901234567890e3", UInt64(0x4484EA15B273B38A)),
        ("0.00000000000000000001e20", UInt64(0x3FF0000000000000)),
        ("1.00000000000000011102230246251565404e0", UInt64(0x3FF0000000000000)),
        ("1.00000000000000011102230246251565405e0", UInt64(0x3FF0000000000001)),
    ]:
        for pad in [0, 1, 7, 8, 15, 16, 32]:
            var doc = String(c[0]) + String(" ") * pad
            assert_equal(
                bitcast[DType.uint64](from_json[Float64](doc)), c[1], doc
            )
            doc = "[" + String(c[0]) + "]" + String(" ") * pad
            assert_equal(
                bitcast[DType.uint64](from_json[List[Float64]](doc)[0]),
                c[1],
                doc,
            )


def test_exponents_match_the_general_path() raises:
    # Zeros past the 19th digit send the same number to `scan_number`.
    var digits = String("9071992547409935182")
    for n in range(1, 20):
        for e in range(-345, 308):
            var m = String(digits[byte=0:1]) + "." + String(digits[byte=1:n])
            if n == 1:
                m += "0"
            var exponent = "e" + String(e)
            var got = from_json[List[Float64]](
                "[" + m + exponent + "]" + String(" ") * 32
            )
            var want = from_json[Float64](m + String("0") * 20 + exponent)
            assert_equal(got[0], want, m + exponent)


def test_exponents_that_are_malformed() raises:
    for num in [
        "1e",
        "1E+",
        "1e-",
        "1.5e",
        "1ee5",
        "1e+-5",
        "1e5.0",
        "1e5e5",
        "1e5x",
        "1.e5",
        ".5e5",
        "01e5",
        "-e5",
        "1e309",
        "-1.7976931348623159e308",
        "1e99999999999999999999",
    ]:
        for pad in [0, 1, 8, 16, 32]:
            var tail = String(" ") * pad
            with assert_raises():
                _ = from_json[Float64](String(num) + tail)
            with assert_raises():
                _ = from_json[List[Float64]]("[" + String(num) + "]" + tail)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
