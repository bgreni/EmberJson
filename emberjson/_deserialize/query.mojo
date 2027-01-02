"""Partial-access JSON Pointer queries over raw input.

`parse_pointer(s, "/a/b/3")` navigates the raw JSON text to one RFC 6901
target and materializes only that subtree. Navigation is a single pass
that never builds anything: sibling values are skipped by their delimiters
alone (a string by its quotes, a container by counting its brackets), so
sparse queries into large documents cost a fraction of a full parse.

Contract (the price of the speed): the TARGET subtree is fully validated
and parsed like any other value, and every container/key actually
traversed is checked — but skipped bytes are only checked for string
boundaries and for a backslash outside a string (which raises); an
unterminated enclosing container or trailing content is not detected
(`parse_pointer('{"a":1', "/a")` returns `1`), and duplicate keys on the
traversed path resolve to the first match.
`parse_pointer('{"bad": nope, "good": 1}', "/good")` succeeds. Use
`from_json[Value]` when whole-document validation matters.

Pointer semantics mirror `resolve_pointer` (RFC 6901): `~0`/`~1`
unescaping, integer tokens address arrays and double as object keys via
their decimal spelling, string tokens against arrays raise. Keys are
compared against their DECODED bytes, so escaped keys in the document
match their unescaped pointer spelling.
"""

from .parser import Parser, ParseOptions
from ._parser_helper import ptr_dist, _next_backslash, copy_to_string
from ._scan import hop_value, skip_string_raw, skip_ws_run
from emberjson._pointer import PointerIndex
from emberjson._utf8 import is_valid_utf8
from emberjson.value import Value
from emberjson.utils import BytePtr
from emberjson.constants import `{`, `}`, `[`, `]`, `,`, `"`, `:`
from emberserde.error import DeserializationError, DerErrorKind
from ._errors import (
    unexpected_eof,
    invalid_utf8,
    expected_key,
    expected_colon,
    expected_separator,
    key_not_found,
    index_out_of_bounds,
    invalid_array_index,
    cannot_traverse,
)
from std.memory import unsafe_memcmp
from std.sys.intrinsics import unlikely


@always_inline
def _q_byte(p: BytePtr, end: BytePtr) raises DeserializationError -> Byte:
    if unlikely(p >= end):
        raise unexpected_eof()
    return p[]


def _key_matches(
    start: BytePtr, end: BytePtr, needle: String
) raises DeserializationError -> Bool:
    """Compares the DECODED bytes of the key content `[start, end)` against
    `needle`; keys containing escapes (rare) are decoded before
    comparison."""
    var nb = needle.as_bytes()
    var bs = _next_backslash(start, end)
    if bs >= end:
        if ptr_dist(start, end) != len(nb):
            return False
        return unsafe_memcmp(start, nb.unsafe_ptr(), len(nb)) == 0
    var decoded = copy_to_string[False](start, end, True, ptr_dist(start, bs))
    return decoded == needle


def parse_pointer[
    options: ParseOptions = ParseOptions()
](s: StringSpan, path: PointerIndex) raises DeserializationError -> Value:
    """Materializes only the value at `path` from a raw JSON string.

    Parameters:
        options: The parsing options applied to the extracted subtree.

    Args:
        s: The input JSON string.
        path: The RFC 6901 pointer to the target. Pass a `String` or
            string literal directly -- the overload below builds the
            `PointerIndex` for you, typed-error and all -- or an
            already-built `PointerIndex`.

    Returns:
        The parsed target as an owned `Value`.

    Raises:
        `DeserializationError` if the path cannot be resolved, if
        anything traversed is malformed, or if the target subtree is
        invalid JSON. Bytes that are merely skipped over are NOT
        grammar-validated (see module docs).
    """
    return _parse_pointer_impl[options](s, path)


def parse_pointer[
    options: ParseOptions = ParseOptions()
](s: StringSpan, path: String) raises DeserializationError -> Value:
    """Overload of `parse_pointer` taking the pointer as a plain `String`
    (or string literal, which adapts to `String` directly).

    `PointerIndex`'s own constructor still raises a bare `Error` (RFC 6901
    syntax like a bad `~` escape or a missing leading `/`); building it
    HERE, inside its own narrow `try`, keeps that translated to a typed
    `DeserializationError` too -- so `parse_pointer(doc, "/a/b")` stays
    fully typed end-to-end, exactly like passing a `PointerIndex` built
    ahead of time. The resolve itself is NOT wrapped: `_parse_pointer_impl`
    is typed now and re-wrapping it would stringify a typed error into a
    second kind suffix.
    """
    var idx: PointerIndex
    try:
        idx = PointerIndex(path)
    except e:
        raise DeserializationError(String(e), DerErrorKind.InvalidValue)
    return _parse_pointer_impl[options](s, idx)


def _parse_pointer_impl[
    options: ParseOptions = ParseOptions()
](s: StringSpan, path: PointerIndex) raises DeserializationError -> Value:
    comptime if options.validate_utf8:
        if not is_valid_utf8(s):
            raise invalid_utf8()
    # An empty pointer addresses the whole document: parse it normally
    # (full validation).
    if len(path.tokens) == 0:
        var whole = Parser[options=options._utf8_validated()](s)
        return whole.parse()

    var end = s.unsafe_ptr().unsafe_offset(s.byte_length())
    # `p` rests on the first byte of a value (or at `end`).
    var p = skip_ws_run(s.unsafe_ptr(), end)
    for ti in range(len(path.tokens)):
        ref token = path.tokens[ti]
        var b = _q_byte(p, end)
        if b == `{`:
            var needle = token.to_key()
            p = skip_ws_run(p.unsafe_offset(1), end)
            while True:
                var kb = _q_byte(p, end)
                if kb == `}`:
                    raise key_not_found(needle)
                if unlikely(kb != `"`):
                    raise expected_key(kb)
                var k_start = p.unsafe_offset(1)
                var k_end = skip_string_raw(p, end).unsafe_offset(-1)
                p = skip_ws_run(k_end.unsafe_offset(1), end)
                var colon = _q_byte(p, end)
                if unlikely(colon != `:`):
                    raise expected_colon(colon)
                p = skip_ws_run(p.unsafe_offset(1), end)
                if _key_matches(k_start, k_end, needle):
                    break
                p = skip_ws_run(hop_value(p, end), end)
                var after = _q_byte(p, end)
                if after == `,`:
                    p = skip_ws_run(p.unsafe_offset(1), end)
                elif after == `}`:
                    raise key_not_found(needle)
                else:
                    raise expected_separator(`}`, after)
        elif b == `[`:
            var remaining: Int
            match token:
                case .index(index):
                    remaining = index
                case .key(ref key):
                    raise invalid_array_index(key)
            p = skip_ws_run(p.unsafe_offset(1), end)
            if _q_byte(p, end) == `]`:
                raise index_out_of_bounds()
            while remaining > 0:
                p = skip_ws_run(hop_value(p, end), end)
                var after = _q_byte(p, end)
                if after == `,`:
                    p = skip_ws_run(p.unsafe_offset(1), end)
                elif after == `]`:
                    raise index_out_of_bounds()
                else:
                    raise expected_separator(`]`, after)
                remaining -= 1
        else:
            match token:
                case .key(ref key):
                    raise cannot_traverse(key, by_key=True)
                case .index(index):
                    raise cannot_traverse(String(index), by_key=False)

    # Materialize (and fully validate) just the target subtree. `p` is at
    # the end when the pointer's last token was matched by the final
    # `"key":` of a truncated document.
    if unlikely(p >= end):
        raise unexpected_eof()
    var target = Parser[options=options._utf8_validated()](
        ptr=p, length=ptr_dist(p, end)
    )
    return target.parse_value()


@always_inline
def try_parse_pointer[
    options: ParseOptions = ParseOptions()
](s: StringSpan, path: String) -> Optional[Value]:
    try:
        return parse_pointer[options](s, path)
    except:
        return {}
