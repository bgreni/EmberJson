# A string with an escape in it is read by the typed parser in two passes of
# its own: a scan for the closing quote, then one pass that checks its bytes
# and decodes its escapes straight into the `String`. A skipped one is
# checked in a single pass, its escapes where they stand. A string either
# does not pass is the `Parser`'s, read again from its opening quote.
#
# So both must end exactly as the `Parser` alone ends on the same bytes: the
# same text, or the same error, whatever is wrong and in whatever order --
# an escape that names nothing, a `\u` that does not decode, a control byte,
# bytes that are not UTF-8, the end of the input. And what they decode must
# be right in itself, wherever in a word, a chunk or the input's last bytes
# an escape falls.

from std.testing import assert_equal, assert_true, TestSuite
from emberjson import from_json, parse_pointer, ParseOptions, Value
from emberjson._deserialize import Parser
from emberjson._deserialize._errors import invalid_utf8
from emberjson._utf8 import is_valid_utf8


struct OnlyId(Defaultable, Movable):
    var id: Int

    def __init__(out self):
        self.id = 0


comptime _RAW = ParseOptions(ignore_unicode=True)


def _text(bytes: Span[Byte, _]) -> String:
    """`bytes` for a failure's message: they need not be UTF-8."""
    var text = String()
    for b in bytes:
        if 0x20 <= b < 0x7F:
            text += chr(Int(b))
        else:
            text += "<" + hex(b) + ">"
    return text^


def _joined(parts: List[List[Byte]]) -> List[Byte]:
    var bytes = List[Byte]()
    for part in parts:
        bytes.extend(Span(part))
    return bytes^


def _bytes(s: StringSpan) -> List[Byte]:
    return List[Byte](s.as_bytes())


def _parser_reads[
    o: ImmOrigin, options: ParseOptions
](doc: Span[Byte, o], at: Int, after: Int) -> String:
    """How the `Parser` alone reads the string that opens at `doc[at]`,
    when `after` more bytes follow it: "ok:" and its text, the error's
    message, or "ends early" for a string that closes sooner. A document
    that is not UTF-8 fails as that whatever else is wrong with it, as
    `from_json` has it."""
    if not is_valid_utf8(doc):
        return invalid_utf8().message.copy()
    var p = Parser[o, options](doc[at:])
    try:
        var read = p.read_string()
        if p.bytes_remaining() != after:
            return "ends early"
        return "ok:" + read
    except e:
        return e.message.copy()


def _parser_skips[
    o: ImmOrigin
](doc: Span[Byte, o], at: Int, after: Int) -> String:
    """`_parser_reads` for a string that is validated, not read."""
    if not is_valid_utf8(doc):
        return invalid_utf8().message.copy()
    var p = Parser[o, ParseOptions()](doc[at:])
    try:
        _ = p.expect_string_bytes()
        if p.bytes_remaining() != after:
            return "ends early"
        return "ok"
    except e:
        return e.message.copy()


def _check_same(got: String, want: String, shown: String) raises:
    if want == "ends early":
        # What follows the string is no part of the list or object.
        assert_true(not got.startswith("ok"), shown)
    else:
        assert_equal(got, want, shown)


def _typed_reads[options: ParseOptions](doc: Span[Byte, _]) -> String:
    """`_parser_reads` for the one string of the list `doc`."""
    try:
        var read = from_json[List[String], options](
            StringSpan(unsafe_from_utf8=doc)
        )
        if len(read) != 1:
            return String("a list of ", len(read), ": ", _text(doc))
        return "ok:" + read[0]
    except e:
        return e.message.copy()


def _typed_skips(doc: Span[Byte, _]) -> String:
    try:
        _ = from_json[OnlyId](StringSpan(unsafe_from_utf8=doc))
        return "ok"
    except e:
        return e.message.copy()


def _same_as_parser(token: List[Byte]) raises:
    """`token` (a string, or the start of one) ends as the `Parser` ends on
    it: read from a list, skipped as an unknown field, at the input's end
    and far from it. Nothing after the token holds a quote that could close
    it."""
    for pad in ["", "                                "]:
        var after = 1 + pad.byte_length()
        var in_list = _joined([_bytes("["), token.copy(), _bytes("]" + pad)])
        var shown = _text(in_list)
        _check_same(
            _typed_reads[ParseOptions()](in_list),
            _parser_reads[options=ParseOptions()](in_list, 1, after),
            shown,
        )
        _check_same(
            _typed_reads[_RAW](in_list),
            _parser_reads[options=_RAW](in_list, 1, after),
            shown,
        )
        var lead = '{"id":7,"zz":'
        var in_field = _joined([_bytes(lead), token.copy(), _bytes("}" + pad)])
        _check_same(
            _typed_skips(in_field),
            _parser_skips(in_field, lead.byte_length(), after),
            _text(in_field),
        )


def test_every_sequence_ends_as_the_parser_ends() raises:
    # Every sequence of up to three of these, closed and left open: plain
    # runs that end inside a word, a chunk and past one; each kind of
    # escape; and each kind of error, before and after one another.
    var pieces: List[List[Byte]] = [
        _bytes("a"),
        _bytes("bcdefghij"),
        _bytes("0123456789abcdefg"),
        _bytes("\\n"),
        _bytes('\\"'),
        _bytes("\\\\"),
        _bytes("\\/"),
        _bytes("\\u0041"),
        _bytes("\\u00e9"),
        _bytes("\\u4E2d"),
        _bytes("\\ud83d\\ude00"),
        _bytes("é"),
        _bytes("\\q"),
        _bytes("\\u12G4"),
        _bytes("\\u12"),
        _bytes("\\uD800"),
        _bytes("\\uDC00"),
        _bytes("\\uD800\\u0041"),
        _bytes("\\uD800\\n"),
        _bytes("\\"),
        [0x01],
        [0x1F],
        [0xFF],
        [0xC3],
    ]
    # An empty last piece: the shorter sequences are those that end in it.
    var n = len(pieces)
    pieces.append(List[Byte]())
    for i in range(n):
        for j in range(n + 1):
            for k in range(n + 1):
                if j == n and k != n:
                    continue
                var body = _joined(
                    [pieces[i].copy(), pieces[j].copy(), pieces[k].copy()]
                )
                _same_as_parser(_joined([_bytes('"'), body.copy()]))
                _same_as_parser(
                    _joined([_bytes('"'), body.copy(), _bytes('"')])
                )


def test_input_ends_at_every_byte() raises:
    for token in [
        '"abc\\ndef\\u00e9ghi\\ud83d\\ude00jklmnopqrstuvwxyz\\"\\\\0123\\t"',
        '"\\u4e2d\\u6587 é日本語 \\/\\b\\f\\r 0123456789abcdef0123456789\\n"',
    ]:
        for n in range(1, token.byte_length() + 1):
            _same_as_parser(List[Byte](token.as_bytes()[0:n]))


def _check_decoded(raw: List[Byte], expected: List[Byte]) raises:
    """The string content `raw` decodes to `expected`: as the root (where
    its closing quote is the input's last byte), in a list followed by
    more, as a `Value`, and it is passed when skipped."""
    var shown = _text(raw)
    var want = StringSpan(unsafe_from_utf8=Span(expected))
    var root = _joined([_bytes('"'), raw.copy(), _bytes('"')])
    var root_span = StringSpan(unsafe_from_utf8=Span(root))
    assert_equal(from_json[String](root_span), want, shown)
    match from_json[Value](root_span):
        case .string(ref s):
            assert_equal(s, want, shown)
        case _:
            assert_true(False, shown)
    var in_list = _joined(
        [_bytes(' [ "'), raw.copy(), _bytes('" , "0123456789abcdefghij" ] ')]
    )
    var read = from_json[List[String]](
        StringSpan(unsafe_from_utf8=Span(in_list))
    )
    assert_equal(read[0], want, shown)
    assert_equal(read[1], "0123456789abcdefghij", shown)
    var in_field = _joined([_bytes('{"zz":"'), raw.copy(), _bytes('","id":7}')])
    assert_equal(
        from_json[OnlyId](StringSpan(unsafe_from_utf8=Span(in_field))).id,
        7,
        shown,
    )


def test_an_escape_at_every_position() raises:
    # Each escape after 0 to 40 plain bytes and before 0 to 40 more: in
    # every byte of a word, of a chunk, and of the input's last bytes.
    var escapes: List[List[List[Byte]]] = [
        [_bytes("\\n"), [0x0A]],
        [_bytes('\\"'), [0x22]],
        [_bytes("\\\\"), [0x5C]],
        [_bytes("\\u0041"), [0x41]],
        [_bytes("\\u00E9"), [0xC3, 0xA9]],
        [_bytes("\\u4e2d"), [0xE4, 0xB8, 0xAD]],
        [_bytes("\\uD83D\\uDE00"), [0xF0, 0x9F, 0x98, 0x80]],
    ]
    for escape in escapes:
        for n in range(41):
            for i in range(n + 1):
                var before = _bytes("x" * i)
                var after = _bytes("y" * (n - i))
                _check_decoded(
                    _joined([before.copy(), escape[0].copy(), after.copy()]),
                    _joined([before.copy(), escape[1].copy(), after.copy()]),
                )


def test_each_escape_and_code_point_range() raises:
    var cases: List[List[List[Byte]]] = [
        [_bytes('\\b\\f\\n\\r\\t\\/\\\\\\"'), [8, 12, 10, 13, 9, 47, 92, 34]],
        [_bytes('\\\\\\"\\\\\\\\\\"'), _bytes('\\"\\\\"')],
        [_bytes('\\"\\"\\"'), _bytes('"""')],
        # The first and last code point of each UTF-8 length.
        [_bytes("\\u0000"), [0x00]],
        [_bytes("\\u007F"), [0x7F]],
        [_bytes("\\u0080"), [0xC2, 0x80]],
        [_bytes("\\u07ff"), [0xDF, 0xBF]],
        [_bytes("\\u0800"), [0xE0, 0xA0, 0x80]],
        [_bytes("\\uD7FF"), [0xED, 0x9F, 0xBF]],
        [_bytes("\\uE000"), [0xEE, 0x80, 0x80]],
        [_bytes("\\uffff"), [0xEF, 0xBF, 0xBF]],
        [_bytes("\\uD800\\uDC00"), [0xF0, 0x90, 0x80, 0x80]],
        [_bytes("\\uD83F\\uDFFF"), [0xF0, 0x9F, 0xBF, 0xBF]],
        [_bytes("\\uD840\\uDC00"), [0xF0, 0xA0, 0x80, 0x80]],
        [_bytes("\\udbff\\udfff"), [0xF4, 0x8F, 0xBF, 0xBF]],
        # Escapes back to back, and among bytes that are not ASCII.
        [_bytes("\\u0041\\u00e9\\u4e2d\\ud83d\\ude00\\n"), _bytes("Aé中😀\n")],
        [_bytes("é\\n日本\\u00e9語😀\\t"), _bytes("é\n日本é語😀\t")],
        [_bytes("\\ud83d\\ude00\\ud83d\\ude00"), _bytes("😀😀")],
    ]
    for c in cases:
        _check_decoded(c[0].copy(), c[1].copy())
    # A long plain run on either side of the first escape.
    var run = "0123456789abcdef" * 9
    _check_decoded(
        _bytes(run + "\\u00e9" + run + "\\n"), _bytes(run + "é" + run + "\n")
    )


def test_keys_spelled_with_escapes() raises:
    assert_equal(from_json[OnlyId]('{"\\u0069d":7}').id, 7)
    assert_equal(from_json[OnlyId]('{"i\\u0064":7}').id, 7)
    assert_equal(from_json[OnlyId]('{"a\\nb":[1],"i\\u0064":7}').id, 7)
    var read = from_json[Dict[String, Int]]('{"a\\tb":1,"\\u00e9\\\\":2}')
    assert_equal(read["a\tb"], 1)
    assert_equal(read["é\\"], 2)
    for key in ['"i\\x"', '"i\\u00G4"', '"i\\uD800"', '"i\\n\x01"', '"i\\n']:
        var doc = "{" + key + ":7}"
        var want = _parser_reads[options=ParseOptions()](doc.as_bytes(), 1, 3)
        assert_true(not want.startswith("ok:"), doc)
        assert_equal(_typed_skips(doc.as_bytes()), want, doc)


def test_pointer_keys_decode_as_before() raises:
    # `parse_pointer` passes over the keys it does not want by their quotes
    # alone, and decodes one only to compare it: a key's escapes are
    # checked, its other bytes are not.
    assert_equal(parse_pointer('{"\\u0062\\n":1,"\\u0062":2}', "/b"), 2)
    assert_equal(parse_pointer('{"a\\n\x01":1,"\\u0062\x01":2,"b":3}', "/b"), 3)
    assert_equal(parse_pointer('{"a\\n\x01":1,"\\u0062\x01":2}', "/b\x01"), 2)
    for doc in [
        '{"a\\q":1,"b":2}',
        '{"a\\u12G4":1,"b":2}',
        '{"\\uD800":1,"b":2}',
    ]:
        try:
            _ = parse_pointer(doc, "/b")
            assert_true(False, doc)
        except:
            pass


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
