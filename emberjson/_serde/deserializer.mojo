"""EmberJson's reflection `Deserializer`: one pass over the input, in
glaze's shape.

`EmberJsonCursor` is a byte pointer walking the caller's own buffer, with no
index built ahead of it, no copy and no padding. Each read skips whitespace
by testing the byte it expects first, so minified input never enters a
whitespace loop; a string is one scan for its closing quote and one copy;
`true` and `false` are compared in place; numbers take `_number`'s inline
fast paths; `null`, the numbers those leave and everything that fails go
through the hand-written `Parser`, which the cursor wraps and whose position
is the cursor's.

Errors are the `Parser`'s own or the shared `_errors` constructors, raised
where the `Value` parser raises them for the same input
(`test/emberjson/test_error_parity.mojo`), and emberserde adds the paths.
Nesting depth is counted on that `Parser`, container for container, against
`options.max_depth`.
"""

from std.bit import count_trailing_zeros
from std.math import iota
from std.memory.unsafe import bitcast
from std.sys.intrinsics import unlikely, likely

from emberjson._deserialize import Parser, ParseOptions, StrictOptions
from emberjson._deserialize._parser_helper import (
    copy_to_string,
    ptr_dist,
    isdigit,
    _TOKEN_END_OK,
    glued,
    TRUE,
    ALSE,
)
from emberjson._deserialize._errors import (
    after_value,
    trailing_comma,
    expected_enum_tag,
    trailing_content,
    duplicate_key,
    expected_length,
    expected_single_key,
    invalid_utf8,
)
from emberjson._deserialize._number import try_parse_int, try_parse_float64
from emberjson._deserialize._scan import (
    _nibbles,
    hop_value,
    closing_quote,
    scan_escaped,
    scan_plain,
    skip_container_raw,
    skip_ws_guess,
    skip_ws_run,
)
from emberjson._utf8 import is_valid_utf8_within
from emberjson.constants import (
    `[`,
    `]`,
    `{`,
    `}`,
    `"`,
    `:`,
    `,`,
    `n`,
    `t`,
    `f`,
    `e`,
    `.`,
    `-`,
    `+`,
    ` `,
    `\\`,
)
from emberjson.utils import BytePtr, lut, StackArray
from emberjson.value import Value

from emberserde.deserialize import (
    BorrowingDeserializer,
    Deserializable,
    RawKind,
    RepeatPolicy,
    SelfDescribingDeserializer,
    SeqDerState,
    MapDerState,
    StructDerState,
    TupleDerState,
    EnumDerState,
    deserialize,
)
from emberserde.error import DeserializationError
from emberserde.field import Alias
from emberserde.field_meta import (
    count_annotations,
    field_index,
    is_skipped,
    static_wire_name,
)
from emberserde.enums import (
    active_case,
    case_names,
    is_enum,
    resolve_variant,
)
from emberserde.utils import Base
from std.bit import count_leading_zeros
from std.builtin.rebind import rebind_var
from std.reflection import reflect


@always_inline
def _key_hash(p: BytePtr, n: Int) -> UInt64:
    """A fast, non-cryptographic hash of the `n` bytes at `p` (in bounds)."""
    var h = UInt64(n) * 0x9E3779B97F4A7C15
    # The last bytes are read as words that may overlap, not one at a time.
    var tail: UInt64 = 0
    if n >= 8:
        var i = 0
        while i + 8 < n:
            h = (h ^ p.unsafe_offset(i).unsafe_bitcast[UInt64]()[]) * (
                0xFF51AFD7ED558CCD
            )
            h ^= h >> 29
            i += 8
        tail = p.unsafe_offset(n - 8).unsafe_bitcast[UInt64]()[]
    elif n >= 4:
        tail = UInt64(p.unsafe_bitcast[UInt32]()[]) | (
            UInt64(p.unsafe_offset(n - 4).unsafe_bitcast[UInt32]()[]) << 32
        )
    elif n > 0:
        tail = (
            UInt64(p[])
            | (UInt64(p[unsafe_offset=n >> 1]) << 8)
            | (UInt64(p[unsafe_offset=n - 1]) << 16)
        )
    h = (h ^ tail) * 0xC4CEB9FE1A85EC53
    return h ^ (h >> 32)


@always_inline
def _de[
    T: AnyType
](mut sub: EmberJsonDeserializer) raises DeserializationError -> T:
    """`deserialize[T]` without the dispatcher's call: a type's own
    `deserialize` inlines as far as it is marked to (a scalar's read, an
    empty list's check) into the state that reads it."""
    comptime if T == Bool:
        # emberserde's `Bool.deserialize`, which is not marked to inline.
        comptime assert conforms_to(T, Movable), "unreachable: T == Bool"
        return rebind_var[T](sub.expect_bool())
    elif conforms_to(T, Deserializable):
        return T.deserialize(sub)
    else:
        return deserialize[T](sub)


@no_inline
def _check_utf8(p: BytePtr, n: Int, end: BytePtr) raises DeserializationError:
    """Raises unless the `n` bytes at `p` -- a string's content, or a whole
    value's span -- are UTF-8. A value is delimited by ASCII bytes, so its
    bytes are valid on their own exactly when they are valid in place.
    `end` is the end of the input they lie in."""
    if not is_valid_utf8_within(p, n, ptr_dist(p.unsafe_offset(n), end)):
        raise invalid_utf8()


comptime _KEY_WORDS_MAX = 5


def _key_words[T: AnyType]() -> Int:
    """How many 8-byte words hold the longest wire name of `T` and its two
    quotes: the width of a `_key_table` entry. At most `_KEY_WORDS_MAX`."""
    var longest = 0
    comptime for i in range(reflect[T].field_count()):
        longest = max(longest, static_wire_name[T, i]().byte_length())
    return min((longest + 9) // 8, _KEY_WORDS_MAX)


def _key_table[
    T: AnyType
]() -> StackArray[
    UInt64, (reflect[T].field_count() + 1) * (2 * _key_words[T]() + 1)
]:
    """For each field of `T`, by declaration index, what the input holds
    when its next key is that field's: `W = _key_words[T]()` words of the
    bytes `"name"`, `W` words of the mask that selects them, and their
    count. `EmberJsonStructDe` tests a key against the entry of each
    field of a small struct, and of the field declared after the last
    key's in a larger one.

    The entry past the last field is one no input matches (a first byte of
    0), and so is that of a field whose key must take the scanned path: a
    skipped field, a name too long for `W` words, or one holding a byte no
    plain key can (a quote, a backslash, a control byte). So is every
    entry of a struct with an `Alias`, which can bind another field's
    name before that field does."""
    comptime N = reflect[T].field_count()
    comptime W = _key_words[T]()
    comptime STRIDE = 2 * W + 1
    var t = StackArray[UInt64, (N + 1) * STRIDE](fill=0)
    var aliased = False
    comptime for i in range(N):
        aliased = aliased or count_annotations[T, i, Alias]() > 0
    comptime for i in range(N + 1):
        var plain = False
        comptime if i < N:
            var name = static_wire_name[T, i]()
            var n = name.byte_length()
            plain = not aliased and not is_skipped[T, i]() and n + 2 <= 8 * W
            for b in name.as_bytes():
                if b < ` ` or b == `"` or b == `\\`:
                    plain = False
            if plain:
                for j in range(n + 2):
                    var b = (
                        `"` if j == 0 or j == n + 1 else name.as_bytes()[j - 1]
                    )
                    var shift = UInt64(8 * (j % 8))
                    t.unsafe_get(i * STRIDE + j // 8) |= UInt64(b) << shift
                    t.unsafe_get(i * STRIDE + W + j // 8) |= (
                        UInt64(0xFF) << shift
                    )
                t.unsafe_get(i * STRIDE + 2 * W) = UInt64(n + 2)
        if not plain:
            t.unsafe_get(i * STRIDE + W) = ~UInt64(0)
    return t^


def _key_bits[T: AnyType]() -> Int:
    """The base-2 logarithm of the slots in `_key_slots[T]()`: enough of
    them (half the square of the field count, up to 1024) that a multiplier
    which sends every name to its own is found in a few tries."""
    var bits = 3
    while bits < 10 and (1 << bits) < reflect[T].field_count() ** 2 // 2:
        bits += 1
    return bits


@always_inline
def _key_slot(
    first: UInt64, last: UInt64, n: Int, attempt: Int, bits: Int
) -> Int:
    """The slot of a key of `n` bytes from the first and the last 8 bytes
    of it and its quotes (all of them, zero-filled, when they are fewer:
    see `resolve_key`)."""
    return Int(
        (
            ((first ^ (last << 29 | last >> 35)) + UInt64(n))
            * (UInt64(attempt) * 0x9E3779B97F4A7C15 | 1)
        )
        >> UInt64(64 - bits)
    )


# A key is tested against every name of its struct when that is at most
# this many words (fields times `_key_words`).
comptime _KEY_CHAIN_WORDS = 16


def _key_slots[T: AnyType]() -> StackArray[UInt8, (1 << _key_bits[T]()) + 1]:
    """A perfect hash of `T`'s keys: for each `_key_slot`, the field whose
    `_key_table` entry the key hashed to it is tested against (the entry
    nothing matches, in a slot no name has), then the `attempt` that gave
    every name its own slot.

    That is 0, and `field_index` resolves the keys, when none did (two
    names of one length that start and end alike, say), when there are
    more fields than a byte counts, and when there are so few (see
    `_KEY_CHAIN_WORDS`) that `EmberJsonStructDe` tries each."""
    # ponytail: one multiplier into at most 1024 slots, 63 tries. Past
    # some 90 fields none is likely to be found; a second level
    # (a displacement per bucket) if structs that wide ever matter.
    comptime N = reflect[T].field_count()
    comptime STRIDE = 2 * _key_words[T]() + 1
    comptime BITS = _key_bits[T]()
    var keys = _key_table[T]()
    var slots = StackArray[UInt8, (1 << BITS) + 1](fill=0)
    comptime CHAINED = N * _key_words[T]() <= _KEY_CHAIN_WORDS
    for attempt in range(1, 64 if not CHAINED and N < 256 else 0):
        for s in range(1 << BITS):
            slots.unsafe_get(s) = UInt8(N)
        var perfect = True
        for i in range(N):
            var count = Int(keys.unsafe_get(i * STRIDE + STRIDE - 1))
            if count == 0:
                continue
            var last: UInt64 = 0
            for j in range(8):
                var at = max(count - 8, 0) + j
                last |= (
                    (
                        keys.unsafe_get(i * STRIDE + at // 8)
                        >> UInt64(at % 8 * 8)
                    )
                    & 0xFF
                ) << UInt64(8 * j)
            var slot = _key_slot(
                keys.unsafe_get(i * STRIDE), last, count - 2, attempt, BITS
            )
            perfect = perfect and Int(slots.unsafe_get(slot)) == N
            slots.unsafe_get(slot) = UInt8(i)
        if perfect:
            slots.unsafe_get(1 << BITS) = UInt8(attempt)
            break
    return slots^


@always_inline
def _key_is[T: AnyType](q: BytePtr, field: Int) -> Bool:
    """Whether the `8 * _key_words[T]()` bytes at `q` (readable) start
    with the `_key_table[T]()` entry of `field`."""
    comptime KEYS = _key_table[T]()
    comptime W = _key_words[T]()
    var diff: UInt64 = 0
    comptime for w in range(W):
        diff |= (
            q.unsafe_offset(8 * w).unsafe_bitcast[UInt64]()[]
            ^ lut[KEYS](field * (2 * W + 1) + w)
        ) & lut[KEYS](field * (2 * W + 1) + W + w)
    return diff == 0


def _unchecked_number_bound[
    o: ImmOrigin
](start: BytePtr[o], size: Int) -> BytePtr[o]:
    """The bound below which a number may be read `unchecked` (see
    `ingest_digits`): one past the last byte, 16 or more bytes before the
    end of the `size` bytes at `start`, that no number holds.

    A number scan started at or before that byte only moves over number
    bytes, so it stops there at the latest, and the widest read it makes
    (16 bytes, from wherever it stands) ends inside the input. Found once
    per input, walking back from the end: nearly always within a byte or
    two.
    """
    var i = size - 16
    while i >= 0:
        var b = start[unsafe_offset=i]
        if not (
            isdigit(b) or b == `.` or b == `-` or b == `+` or (b | 0x20) == `e`
        ):
            return start.unsafe_offset(i + 1)
        i -= 1
    return start


struct _KeyHashes(Movable):
    """The hashes of the keys an object has had so far. The top halves of
    the first `INLINE` are the lanes of one vector, compared with each key
    at once, so a small object allocates nothing; the rest are in an
    open-addressed table on the heap. Half a hash is enough to send the
    caller back to the earlier keys, which is all a whole one does.

    One vector and not an array: a map's state is passed field by field,
    so each element of an array would cost every key."""

    comptime INLINE = 8
    var inline: SIMD[DType.uint32, Self.INLINE]
    var count: Int
    # Empty, or a power of two long and at most half full. 0 is a free
    # slot, here and in `inline`.
    var table: List[UInt64]

    def __init__(out self):
        self.inline = SIMD[DType.uint32, Self.INLINE](0)
        self.count = 0
        self.table = List[UInt64]()

    @always_inline
    def add(mut self, key_hash: UInt64) -> Bool:
        """Records a key's hash. True when an earlier key had the same."""
        var top = UInt32(key_hash >> 32) | 1  # Never the free-slot mark.
        var repeated = self.inline.eq(top).reduce_or()
        self.count += 1
        if likely(self.count <= Self.INLINE):
            self.inline[self.count - 1] = top
            return repeated
        return self._spill(key_hash | 1) or repeated

    @no_inline
    def _spill(mut self, h: UInt64) -> Bool:
        """`add` for the keys after the first `INLINE`."""
        if 2 * (self.count - Self.INLINE) > len(self.table):
            var old = List[UInt64](length=max(32, 2 * len(self.table)), fill=0)
            swap(old, self.table)
            for x in old:
                if x != 0:
                    _ = self._insert(x)
        return self._insert(h)

    def _insert(mut self, h: UInt64) -> Bool:
        """Puts `h` in the table. True when it was already there."""
        var mask = len(self.table) - 1
        # The first slot is the top bits of `h` times a multiplier made
        # from the table's address, which the input cannot know. Keys
        # chosen so that their hashes share a slot (`_key_hash` is no
        # secret) would have every probe walk all the keys before it.
        # ponytail: as secret as ASLR makes an address; a per-process
        # random multiplier from the OS if that is ever too little.
        var by = UInt64(Int(self.table.unsafe_ptr())) * 0x9E3779B97F4A7C15 | 1
        var i = Int((h * by) >> UInt64(count_leading_zeros(mask)))
        while True:
            var slot = self.table.unsafe_get(i)
            if slot == h:
                return True
            if slot == 0:
                self.table.unsafe_get(i) = h
                return False
            i = (i + 1) & mask


def _check_duplicate_key[
    origin: ImmOrigin, options: ParseOptions
](
    members: BytePtr[origin],
    stop: BytePtr[origin],
    end: BytePtr[origin],
    name: String,
) raises DeserializationError:
    """Raises `DuplicateField` when a key of the object whose members start
    at `members` decodes to `name`, the key that opens at `stop`. Called
    only when `name`'s hash repeats, which a collision can also cause.

    The members before `stop` have all been read, so they are walked by
    their delimiters alone."""
    var q = skip_ws_run(members, end)
    while q < stop:
        var key = Parser[origin, options](ptr=q, length=ptr_dist(q, end))
        if key.read_string() == name:
            raise duplicate_key(name)
        # Past the `:`, the value and the `,` after it.
        q = skip_ws_run(skip_ws_run(key.data.p, end).unsafe_offset(1), end)
        q = skip_ws_run(hop_value(q, end), end)
        q = skip_ws_run(q.unsafe_offset(1), end)


struct EmberJsonCursor[
    origin: ImmOrigin, options: ParseOptions = ParseOptions()
](Movable):
    """A `Parser` over the caller's (unpadded) input, read token by token:
    its position is the cursor. An `EmberJsonDeserializer` reads through a
    pointer to one.

    `peek()` skips whitespace and returns the next token's first byte, or 0
    at the end of the input, which no consumer accepts; `advance()` consumes
    one byte. Nothing reads outside the input: wide reads are gated on the
    bytes left (or on `num_safe`), and what fails them goes to a
    bytewise scan or to the `Parser`'s checked readers.

    The hot readers are inlined into emberserde's loops and call out only
    with scalars (`skip_ws_guess`, the `_scan` functions): a call that took
    the cursor itself would force it into memory around every token. The
    rare paths are `@no_inline` methods.
    """

    var p: Parser[Self.origin, Self.options]
    # Numbers that start before this are read `unchecked`: see
    # `_unchecked_number_bound`.
    var num_safe: BytePtr[Self.origin]
    # `skip_ws_guess`'s memo: the length of the last whitespace run at each
    # nesting depth. One word and not an array, which would hold a
    # by-value cursor in memory.
    var indent: UInt64

    def __init__(out self, s: StringSpan[Self.origin]):
        self = Self(s.as_bytes())

    def __init__(out self, b: Span[Byte, Self.origin]):
        self.p = Parser[Self.origin, Self.options](b)
        self.num_safe = _unchecked_number_bound(self.p.data.start, self.p.size)
        self.indent = 0

    @always_inline
    def peek(mut self) -> Byte:
        """Skips whitespace and returns the byte at the cursor, the first
        of the next token, or 0 at the end of the input.

        The byte a reader expects is nearly always right there, or behind
        one space; only other whitespace leaves the inlined code."""
        var at = self.p.data.p
        var end = self.p.data.end
        if unlikely(at >= end):
            return 0
        var b = at[]
        if likely(b > ` `):
            return b
        if likely(ptr_dist(at, end) >= 2):
            var after = at[unsafe_offset=1]
            # `&`: one branch, not one on which whitespace byte this is.
            if (b == ` `) & (after > ` `):
                self.p.data.p = at.unsafe_offset(1)
                return after
        var next = skip_ws_guess(at, end, self.p.depth, self.indent)
        self.p.data.p = next
        if unlikely(next >= end):
            return 0
        return next[]

    @always_inline
    def advance(mut self):
        """Consumes the byte `peek()` returned (never the 0 of the end)."""
        self.p.data.p = self.p.data.p.unsafe_offset(1)

    @always_inline
    def expect_open(mut self, expected: Byte) raises DeserializationError:
        """Consumes the `[` or `{` that opens a value and counts its level.
        A different complete value there is a shape mismatch rather than
        malformed JSON."""
        if unlikely(self.peek() != expected):
            raise self.p.shape_error(
                StaticString("an array") if expected
                == `[` else StaticString("an object")
            )
        self.advance()
        self.p.enter_container()

    @always_inline
    def expect_close(mut self, close: Byte) raises DeserializationError:
        """Consumes the `close` that ends a container and leaves its
        level."""
        if unlikely(self.peek() != close):
            raise self.p.separator_error(close)
        self.advance()
        self.p.depth -= 1

    @always_inline
    def expect_colon(mut self) raises DeserializationError:
        if unlikely(self.peek() != `:`):
            raise self.p.colon_error()
        self.advance()

    @always_inline
    def check_token_end(self) raises DeserializationError:
        """After a number or literal: the byte after it must end the token
        (`12x` is one token)."""
        if self.p.data.dist() <= 0:
            return
        var b = self.p.data.p[]
        if unlikely(not lut[_TOKEN_END_OK](Int(b))):
            raise after_value(b)

    @always_inline
    def check_glued(self) raises DeserializationError:
        """`check_token_end` after a value of any kind that the `Parser`
        read: only a number or literal can have a byte glued to it."""
        if self.p.data.dist() > 0:
            var b = self.p.data.p[]
            if unlikely(glued(self.p.data.p[unsafe_offset=-1], b)):
                raise after_value(b)

    # --- numbers --------------------------------------------------------------

    @always_inline
    def at_unchecked_number(mut self) -> Bool:
        """Skips whitespace: whether a number at the next token may be read
        `unchecked`. The token is tested first: after a `,` or a `[` the
        cursor is already on it."""
        var at = self.p.data.p
        if likely(at < self.num_safe and at[] > ` `):
            return True
        _ = self.peek()
        return self.p.data.p < self.num_safe

    @always_inline
    def read_int[DT: DType](mut self) raises DeserializationError -> Scalar[DT]:
        """Reads the integer at the next token with `Parser.expect_int`'s
        own `try_parse_int`, inline and unchecked away from the end of the
        input. Everything else goes through `expect_int` itself."""
        if likely(self.at_unchecked_number()):
            var q = self.p.data
            var v = Scalar[DT]()
            if likely(try_parse_int[DT, unchecked=True, nul_ends=False](q, v)):
                self.p.data.p = q.p
                return v
        return self._read_int_checked[DT]()

    @no_inline
    def _read_int_checked[
        DT: DType
    ](mut self) raises DeserializationError -> Scalar[DT]:
        """`read_int` near the end of the input, on a fraction or exponent,
        or on a token that is not a number: `Parser.expect_int` itself,
        which raises the error for the last two."""
        var v = self.p.expect_int[DT]()
        self.check_token_end()
        return v

    @always_inline
    def read_float64(mut self) raises DeserializationError -> Float64:
        """`read_int` for a Float64, with `try_parse_float64`."""
        if likely(self.at_unchecked_number()):
            var q = self.p.data
            var v = Float64()
            if likely(try_parse_float64[unchecked=True, nul_ends=False](q, v)):
                self.p.data.p = q.p
                return v
        return self.read_float_checked[DType.float64]()

    @no_inline
    def read_float_checked[
        DT: DType
    ](mut self) raises DeserializationError -> Scalar[DT]:
        """`read_float64` near the end of the input, on a long mantissa, or on a
        token that is not a number: `Parser.expect_float` itself."""
        var v = self.p.expect_float[DT]()
        self.check_token_end()
        return v

    # --- literals -------------------------------------------------------------

    @always_inline
    def read_bool(mut self) raises DeserializationError -> Bool:
        """Reads the `true` or `false` at the next token with no branch on
        which it is: its first byte picks the four bytes to expect and
        where, and one compare accepts either."""
        var is_false = self.peek() == `f`
        var at = self.p.data.p.unsafe_offset(Int(is_false))
        # Bounds: `true`, or the `alse` after an `f`, ends within 5 bytes.
        if likely(
            self.p.data.dist() >= 5
            and at.unsafe_bitcast[UInt32]()[] == (ALSE if is_false else TRUE)
        ):
            self.p.data.p = at.unsafe_offset(4)
            self.check_token_end()
            return not is_false
        return self._read_bool_checked()

    @no_inline
    def _read_bool_checked(mut self) raises DeserializationError -> Bool:
        """`read_bool` near the end of the input or on anything but a
        well-ended `true` or `false`."""
        var v = self.p.expect_bool()
        self.check_token_end()
        return v

    @always_inline
    def read_null(mut self) raises DeserializationError:
        """Consumes the `null` at the cursor, which is on its `n`."""
        self.p.expect_null()
        self.check_token_end()

    # --- strings --------------------------------------------------------------

    @always_inline
    def read_string(mut self) raises DeserializationError -> String:
        """Reads the string at the next token: one scan to its closing
        quote, one copy. An escape, a control byte or the end of the input
        sends it to `_read_string_slow`."""
        if unlikely(self.peek() != `"`):
            raise self.p.shape_error("a string")
        var start = self.p.data.p.unsafe_offset(1)
        var end = self.p.data.end
        var hi: UInt64 = 0
        var stop = scan_plain(start, end, hi)
        if likely(stop < end and stop[] == `"`):
            comptime if Self.options.validate_utf8:
                if unlikely(hi != 0):
                    _check_utf8(start, ptr_dist(start, stop), end)
            self.p.data.p = stop.unsafe_offset(1)
            return copy_to_string[Self.options.ignore_unicode](
                start, stop, False
            )
        return self._read_string_slow()

    @always_inline
    def read_short_string(mut self, mut s: String) -> Bool:
        """`read_string` into `s`, done only for a string under 16 bytes of
        plain ASCII, as most values are, that has 16 bytes of input after
        its opening quote. One load finds the closing quote, and the same
        bytes, cleared past it, are the `String`'s inline buffer: no branch
        depends on the length, and the whole read fits in a caller's loop.
        """
        if unlikely(self.peek() != `"`):
            return False
        var start = self.p.data.p.unsafe_offset(1)
        # Bounds: a 16-byte load at `start` needs `end - start >= 16`. (The
        # interpreter cannot run vector loads.)
        if (
            unlikely(ptr_dist(start, self.p.data.end) < 16)
            or __is_run_in_comptime_interpreter
        ):
            return False
        var v = start.unsafe_load[width=16]()
        # As signed bytes, below 0x20 is a control byte or not ASCII.
        var stops = _nibbles(
            v.eq(`"`) | v.eq(`\\`) | bitcast[DType.int8, 16](v).lt(0x20)
        )
        var n = Int(count_trailing_zeros(stops)) >> 2
        if unlikely(stops == 0) or unlikely(start[unsafe_offset=n] != `"`):
            return False
        self.p.data.p = start.unsafe_offset(n + 1)
        # All 16 bytes are stored, so the buffer is one of 16, cut to `n`.
        s = String(unsafe_uninit_length=16)
        s.unsafe_ptr().unsafe_mut_cast[True]().unsafe_store(
            iota[DType.uint8, 16]().lt(UInt8(n)).select(v, 0)
        )
        s.resize(unsafe_uninit_length=n)
        return True

    @no_inline
    def _read_string_slow(mut self) raises DeserializationError -> String:
        """`read_string` for the string the cursor is on when it is not one
        plain run: one scan for its closing quote, one pass that decodes its
        escapes (or finds them wrong) into the `String`. A string with an
        error in it is the `Parser`'s to read again, and raise for; so is
        one that is to stay undecoded."""
        comptime if not Self.options.ignore_unicode:
            var start = self.p.data.p.unsafe_offset(1)
            var hi: UInt64 = 0
            var stop = closing_quote(start, self.p.data.end, hi)
            var ok = stop < self.p.data.end
            comptime if Self.options.validate_utf8:
                if unlikely(ok and hi != 0):
                    ok = is_valid_utf8_within(
                        start,
                        ptr_dist(start, stop),
                        ptr_dist(stop, self.p.data.end),
                    )
            if likely(ok):
                try:
                    var s = copy_to_string(start, stop)
                    self.p.data.p = stop.unsafe_offset(1)
                    return s^
                except:
                    pass
        return self.p.read_string()

    @always_inline
    def check_string(mut self) raises DeserializationError:
        """Validates the string the cursor is on as `read_string` reads it,
        without materializing it."""
        var start = self.p.data.p.unsafe_offset(1)
        var end = self.p.data.end
        var hi: UInt64 = 0
        var stop = scan_plain(start, end, hi)
        if likely(stop < end and stop[] == `"`):
            comptime if Self.options.validate_utf8:
                if unlikely(hi != 0):
                    _check_utf8(start, ptr_dist(start, stop), end)
            self.p.data.p = stop.unsafe_offset(1)
            return
        self._check_string_slow()

    @no_inline
    def _check_string_slow(mut self) raises DeserializationError:
        """`check_string` for a string that is not one plain run: its
        escapes are checked where they stand. A string with an error in it
        is the `Parser`'s to check again, and raise for; so is one whose
        escapes are not to be decoded."""
        var start = self.p.data.p.unsafe_offset(1)
        var stop = self.p.data.end
        var hi: UInt64 = 0
        comptime if not Self.options.ignore_unicode:
            stop = scan_escaped(start, stop, hi)
        if likely(stop < self.p.data.end):
            self.p.data.p = stop.unsafe_offset(1)
        else:
            _ = self.p.expect_string_bytes()
            hi = 1
        comptime if Self.options.validate_utf8:
            if unlikely(hi != 0):
                _check_utf8(
                    start, ptr_dist(start, self.p.data.p), self.p.data.end
                )

    # --- containers -----------------------------------------------------------

    @always_inline
    def next_item(
        mut self, mut first: Bool, close: Byte
    ) raises DeserializationError -> Byte:
        """Steps to the next element of an array or object: consumes the
        separator before it and returns its first byte (0 at the end of the
        input), or returns `close`, left unconsumed, when there is none.
        Separator and trailing-comma rules are the `Parser`'s."""
        var b = self.peek()
        # The `,` is tested first: every element but a container's first
        # and last is behind one.
        if likely(b == `,` and not first):
            self.advance()
            b = self.peek()
            comptime if not (
                StrictOptions.ALLOW_TRAILING_COMMA in Self.options.strict_mode
            ):
                if unlikely(b == close):
                    raise trailing_comma()
            return b
        if b != close:
            if unlikely(not first):
                raise self.p.separator_error(close)
            first = False
        return b

    @always_inline
    def list_next(
        mut self, mut first: Bool, close: Byte
    ) raises DeserializationError -> Bool:
        """`has_next` for arrays and objects."""
        return self.next_item(first, close) != close

    @always_inline
    def next_field_key(
        mut self, mut first: Bool
    ) raises DeserializationError -> Bool:
        """`list_next` for an object's members, which leaves the cursor on
        the opening quote of the next one's key."""
        var b = self.next_item(first, `}`)
        if b == `}`:
            return False
        if unlikely(b != `"`):
            raise self.p.key_error()
        return True

    @always_inline
    def resolve_key[T: AnyType](mut self) raises DeserializationError -> Int:
        """Reads the key the cursor is on and its `:`, and resolves it
        against `T`'s fields. A plain key is matched in place, as a slice
        of the input.

        The key is scanned, and so validated, before it is matched: a
        control byte in it is an error whatever it would have matched.
        """
        var start = self.p.data.p.unsafe_offset(1)
        var end = self.p.data.end
        var hi: UInt64 = 0
        var stop = scan_plain(start, end, hi)
        if likely(stop < end and stop[] == `"`):
            comptime if Self.options.validate_utf8:
                if unlikely(hi != 0):
                    _check_utf8(start, ptr_dist(start, stop), end)
            self.p.data.p = stop.unsafe_offset(1)
            self.expect_colon()
            # A large struct's key, which came out of order, can only be
            # the name in its `_key_slot`.
            comptime SLOTS = _key_slots[T]()
            comptime BITS = _key_bits[T]()
            comptime ATTEMPT = Int(SLOTS[1 << BITS])
            comptime if ATTEMPT != 0:
                var q = start.unsafe_offset(-1)
                # Bounds: `_key_is` loads the `8 * W` bytes at `q`.
                if ptr_dist(q, end) >= 8 * _key_words[T]():
                    var n = ptr_dist(start, stop)
                    # Selects the key and its quotes when they are under 8
                    # bytes. Longer, the 8 that end at the closing quote
                    # start at or after `q`.
                    var fits = ~UInt64(0) >> UInt64(8 * max(6 - n, 0))
                    var last = q.unsafe_offset(max(n - 6, 0))
                    var slot = _key_slot(
                        q.unsafe_bitcast[UInt64]()[] & fits,
                        last.unsafe_bitcast[UInt64]()[] & fits,
                        n,
                        ATTEMPT,
                        BITS,
                    )
                    # Tested by a branch, which is predicted: what reads
                    # the field waits for the slot, not for the test.
                    var field = Int(lut[SLOTS](slot))
                    if _key_is[T](q, field):
                        return field
            return field_index[T](
                StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=start, length=ptr_dist(start, stop)
                    )
                )
            )
        var key = self._read_string_slow()
        self.expect_colon()
        return field_index[T](key)

    @always_inline
    def read_tag[
        T: AnyType, names: List[String], keyed: Bool
    ](mut self) raises DeserializationError -> Int:
        """Reads the enum tag the cursor is on, and its `:` when it is a key,
        and resolves it against `names`: a plain one in place, as a slice of
        the input, once it is scanned."""
        var start = self.p.data.p.unsafe_offset(1)
        var end = self.p.data.end
        var hi: UInt64 = 0
        var stop = scan_plain(start, end, hi)
        if likely(stop < end and stop[] == `"`):
            comptime if Self.options.validate_utf8:
                if unlikely(hi != 0):
                    _check_utf8(start, ptr_dist(start, stop), end)
            self.p.data.p = stop.unsafe_offset(1)
            comptime if keyed:
                self.expect_colon()
            return resolve_variant[T, names](
                StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=start, length=ptr_dist(start, stop)
                    )
                )
            )
        var tag = self._read_string_slow()
        comptime if keyed:
            self.expect_colon()
        return resolve_variant[T, names](tag)

    def skip_container(
        mut self,
    ) raises DeserializationError -> Span[Byte, Self.origin]:
        """Consumes the array or object the cursor is on and returns its
        bytes, found by counting brackets outside strings, as simdjson On
        Demand's `skip_child` does. Nothing inside is validated -- not even
        that the brackets match -- beyond `options.max_depth`, UTF-8 and a
        backslash outside a string: `Lazy.get()` validates the span when it
        reads it."""
        var start = self.p.data.p
        var stop = skip_container_raw(
            start, self.p.data.end, Self.options.max_depth - self.p.depth
        )
        self.p.data.p = stop
        comptime if Self.options.validate_utf8:
            _check_utf8(start, ptr_dist(start, stop), self.p.data.end)
        return Span(unsafe_ptr=start, length=ptr_dist(start, stop))

    def skip_value(mut self) raises DeserializationError:
        """Consumes one value, validated as the readers validate what they
        read: grammar, strings, number and literal syntax, depth.

        Iterative, with one bit per nesting level (set for an object), and
        counted on the `Parser`'s `depth` like any container that is
        read."""
        comptime WORDS = max(1, (Self.options.max_depth + 63) // 64)
        var objects = StackArray[UInt64, WORDS](fill=0)
        var base = self.p.depth
        while True:
            # --- one value ---
            var b = self.peek()
            if b == `"`:
                self.check_string()
            elif b == `{` or b == `[`:
                self.advance()
                self.p.enter_container()
                var level = self.p.depth - 1
                var bit = UInt64(1) << UInt64(level & 63)
                var first = True
                if b == `{`:
                    if self.next_field_key(first):
                        self.check_string()
                        self.expect_colon()
                        objects.unsafe_get(level >> 6) |= bit
                        continue
                elif self.list_next(first, `]`):
                    objects.unsafe_get(level >> 6) &= ~bit
                    continue
                # Empty: `list_next` left the cursor on the close.
                self.advance()
                self.p.depth -= 1
            elif b == `-` or isdigit(b) or b == `+`:
                self.p._validate_number()
                self.check_token_end()
            elif b == `t` or b == `f` or b == `n`:
                self.p._expect_literal()
                self.check_token_end()
            else:
                raise self.p.value_start_error()

            # --- a value completed: close every container it finished ---
            while True:
                if self.p.depth == base:
                    return
                var level = self.p.depth - 1
                var first = False
                if (objects.unsafe_get(level >> 6) >> UInt64(level & 63)) & 1:
                    if self.next_field_key(first):
                        self.check_string()
                        self.expect_colon()
                        break
                elif self.list_next(first, `]`):
                    break
                self.advance()
                self.p.depth -= 1


comptime _Cursor[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
] = Pointer[EmberJsonCursor[origin, options], ptr_origin]


@fieldwise_init
struct EmberJsonSeqDe[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](SeqDerState):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]
    var first: Bool

    @always_inline
    def has_next(mut self) raises DeserializationError -> Bool:
        ref c = self.c[]
        # Minified input, away from its end: a `,` with the next element
        # right behind it. Anything else is `list_next`'s, from the start.
        var at = c.p.data.p
        if likely(at < c.num_safe and not self.first):
            if likely(at[] == `,`):
                var next = at[unsafe_offset=1]
                if likely(next > ` ` and next != `]`):
                    c.p.data.p = at.unsafe_offset(1)
                    return True
        return c.list_next(self.first, `]`)

    def expect_element[T: AnyType](mut self) raises DeserializationError -> T:
        var sub = EmberJsonDeserializer(c=self.c)
        return _de[T](sub)

    @always_inline
    def end(mut self) raises DeserializationError:
        self.c[].expect_close(`]`)


@fieldwise_init
struct EmberJsonMapDe[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](MapDerState):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]
    var first: Bool
    # Strict mode only: hashes of the decoded keys seen so far (`"a"` and
    # `"\u0061"` are duplicates). A repeated hash re-reads the earlier keys
    # from the input to tell a duplicate from a collision, so each key
    # costs one hash instead of a copied, hashed and inserted `String`.
    var seen: _KeyHashes
    # Where the members start (just past the `{`), for that re-read.
    var members: BytePtr[Self.origin]

    @always_inline
    def has_next(mut self) raises DeserializationError -> Bool:
        return self.c[].list_next(self.first, `}`)

    @always_inline
    def expect_key[T: AnyType](mut self) raises DeserializationError -> T:
        # A key is a string whatever `T` reads it as, so anything else is
        # malformed JSON, not a mismatch.
        ref c = self.c[]
        if unlikely(c.peek() != `"`):
            raise c.p.key_error()
        comptime if T == String and not (
            StrictOptions.ALLOW_DUPLICATE_KEYS in Self.options.strict_mode
        ):
            comptime assert conforms_to(T, Base), "unreachable: T == String"
            var at = c.p.data.p
            var key = rebind_var[T](c.read_string())
            ref name = rebind[String](key)
            var h = _key_hash(name.as_bytes().unsafe_ptr(), name.byte_length())
            if unlikely(self.seen.add(h)):
                _check_duplicate_key[Self.origin, Self.options](
                    self.members, at, c.p.data.end, name
                )
            return key^
        elif is_enum[T] and not (
            StrictOptions.ALLOW_DUPLICATE_KEYS in Self.options.strict_mode
        ):
            comptime assert conforms_to(T, Base), "a key is Movable"
            var sub = EmberJsonDeserializer(c=self.c)
            var key = _de[T](sub)
            # The case stands for its name, as an odd number: `add` compares
            # the top half of a hash, with its low bit set.
            var idx = active_case(key)
            if unlikely(self.seen.add(UInt64(2 * idx + 1) << 32)):
                raise duplicate_key(case_names[T]()[idx])
            return key^
        else:
            var sub = EmberJsonDeserializer(c=self.c)
            return _de[T](sub)

    @always_inline
    def expect_value[T: AnyType](mut self) raises DeserializationError -> T:
        self.c[].expect_colon()
        var sub = EmberJsonDeserializer(c=self.c)
        return _de[T](sub)

    @always_inline
    def end(mut self) raises DeserializationError:
        self.c[].expect_close(`}`)


@fieldwise_init
struct EmberJsonStructDe[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](StructDerState):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]
    var first: Bool
    # The field declared after the last key's, which the next key of a
    # struct too large to try every name (`_KEY_CHAIN_WORDS`) is guessed
    # to be.
    var next: Int
    # `at_field`: the next key's distance from the cursor, or -1.
    var skip: Int

    def expect_field_index[
        T: AnyType
    ](mut self) raises DeserializationError -> Optional[Int]:
        ref c = self.c[]
        if not c.next_field_key(self.first):
            return None
        # A key that is a field's name in its quotes needs no scan and no
        # validation. A struct with few fields is tried name by name,
        # against constants; a larger one only for the field its last key
        # left it expecting, and any other key of it is scanned (and
        # hashed: see `resolve_key`) as if never guessed.
        comptime N = reflect[T].field_count()
        var q = c.p.data.p
        # Bounds: `_key_is` loads the `8 * W` bytes at `q`.
        if c.p.data.dist() >= 8 * _key_words[T]():
            comptime if N * _key_words[T]() <= _KEY_CHAIN_WORDS:
                comptime for i in range(N):
                    if _key_is[T](q, i):
                        return self._matched[T](q, i)
            else:
                # `next` is clamped to this `T`'s table: nothing holds a
                # caller to the `T` it began the struct with.
                var guess = min(self.next, N)
                if _key_is[T](q, guess):
                    return self._matched[T](q, guess)
        var idx = c.resolve_key[T]()
        if idx >= 0:
            self.next = idx + 1
        return idx

    @always_inline
    def at_field[T: AnyType, i: Int](mut self) -> Bool:
        ref c = self.c[]
        # Whitespace up to the `,` (or the first key) stays skipped on a
        # miss; `skip` keeps how far past the `,` the key is.
        if self.skip < 0:
            var b = c.peek()
            if self.first:
                self.skip = 0
            elif likely(b == `,`):
                var comma = c.p.data.p
                c.advance()
                _ = c.peek()
                self.skip = ptr_dist(comma, c.p.data.p)
                c.p.data.p = comma
            else:
                return False
        var q = c.p.data.p.unsafe_offset(self.skip)
        comptime W = _key_words[T]()
        if likely(ptr_dist(q, c.p.data.end) >= 8 * W and _key_is[T](q, i)):
            comptime COUNT = Int(_key_table[T]()[i * (2 * W + 1) + 2 * W])
            var before = c.p.data.p
            c.p.data.p = q.unsafe_offset(COUNT)
            if unlikely(c.peek() != `:`):
                c.p.data.p = before
                return False
            c.advance()
            self.first = False
            self.next = i + 1
            self.skip = -1
            return True
        return False

    @always_inline
    def _matched[
        T: AnyType
    ](
        mut self, q: BytePtr[Self.origin], field: Int
    ) raises DeserializationError -> Int:
        """Consumes the key at `q`, which is `field`'s, and its `:`."""
        comptime KEYS = _key_table[T]()
        comptime STRIDE = 2 * _key_words[T]() + 1
        ref c = self.c[]
        c.p.data.p = q.unsafe_offset(
            Int(lut[KEYS](field * STRIDE + STRIDE - 1))
        )
        c.expect_colon()
        self.next = field + 1
        return field

    @always_inline
    def expect_field_value[
        T: AnyType
    ](mut self) raises DeserializationError -> T:
        var sub = EmberJsonDeserializer(c=self.c)
        return _de[T](sub)

    def skip_value(mut self) raises DeserializationError:
        self.c[].skip_value()

    @always_inline
    def end(mut self) raises DeserializationError:
        self.c[].expect_close(`}`)


@fieldwise_init
struct EmberJsonTupleDe[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](TupleDerState):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]
    var first: Bool
    # The tuple's arity.
    var count: Int

    # The array ending early or running on is well-formed JSON of the wrong
    # length.

    @always_inline
    def expect_element[T: AnyType](mut self) raises DeserializationError -> T:
        ref c = self.c[]
        var b = c.peek()
        if not self.first:
            if unlikely(b != `,`):
                if b == `]`:
                    raise expected_length(self.count)
                raise c.p.separator_error(`]`)
            c.advance()
            b = c.peek()
        if unlikely(b == `]`):
            comptime if not (
                StrictOptions.ALLOW_TRAILING_COMMA in Self.options.strict_mode
            ):
                if not self.first:
                    raise trailing_comma()
            raise expected_length(self.count)
        self.first = False
        var sub = EmberJsonDeserializer(c=self.c)
        return _de[T](sub)

    @always_inline
    def end(mut self) raises DeserializationError:
        if unlikely(self.c[].list_next(self.first, `]`)):
            # Malformed input is reported as that, not as a wrong length.
            self.c[].skip_value()
            raise expected_length(self.count)
        self.c[].advance()
        self.c[].p.depth -= 1


@fieldwise_init
struct EmberJsonEnumDe[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](EnumDerState):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]
    var idx: Int

    def variant_index(mut self) raises DeserializationError -> Int:
        return self.idx

    def expect_payload[T: AnyType](mut self) raises DeserializationError -> T:
        var sub = EmberJsonDeserializer(c=self.c)
        return _de[T](sub)

    @always_inline
    def end(mut self) raises DeserializationError:
        # After the payload, as after an object member: a second member
        # is well-formed, but no enum. A malformed one is reported as that.
        var first = False
        if unlikely(self.c[].next_field_key(first)):
            self.c[].check_string()
            self.c[].expect_colon()
            self.c[].skip_value()
            raise expected_single_key()
        self.c[].advance()
        self.c[].p.depth -= 1


@fieldwise_init
struct EmberJsonDeserializer[
    origin: ImmOrigin, options: ParseOptions, ptr_origin: MutOrigin
](BorrowingDeserializer, SelfDescribingDeserializer):
    var c: _Cursor[Self.origin, Self.options, Self.ptr_origin]

    comptime SeqType = EmberJsonSeqDe[
        Self.origin, Self.options, Self.ptr_origin
    ]
    comptime MapType = EmberJsonMapDe[
        Self.origin, Self.options, Self.ptr_origin
    ]
    comptime StructType = EmberJsonStructDe[
        Self.origin, Self.options, Self.ptr_origin
    ]
    comptime TupleType = EmberJsonTupleDe[
        Self.origin, Self.options, Self.ptr_origin
    ]
    comptime EnumType = EmberJsonEnumDe[
        Self.origin, Self.options, Self.ptr_origin
    ]
    comptime Value = Value
    # As a `Dict` and `Value`: the last one wins, where repeats are allowed.
    comptime repeat_policy = (
        RepeatPolicy.LastWins if StrictOptions.ALLOW_DUPLICATE_KEYS
        in Self.options.strict_mode else RepeatPolicy.Error
    )

    @always_inline
    def expect_bool(mut self) raises DeserializationError -> Bool:
        return self.c[].read_bool()

    @always_inline
    def expect_number[
        DT: DType
    ](mut self) raises DeserializationError -> Scalar[DT]:
        # Float64 and integer reads inline into the reader of the field or
        # element (a call per scalar costs more than the code); narrower
        # floats, rare in practice, stay one out-of-line copy.
        comptime if DT == DType.float64:
            return rebind[Scalar[DT]](self.c[].read_float64())
        elif DT.is_integral():
            return self.c[].read_int[DT]()
        else:
            return self._expect_narrow_float[DT]()

    def _expect_narrow_float[
        DT: DType
    ](mut self) raises DeserializationError -> Scalar[DT]:
        ref c = self.c[]
        var b = c.peek()
        if unlikely(not ((isdigit(b) or b == `-`) and c.p.data.p < c.num_safe)):
            return c.read_float_checked[DT]()
        var v = c.p.expect_float[DT, unchecked=True]()
        c.check_token_end()
        return v

    @always_inline
    def expect_string(mut self) raises DeserializationError -> String:
        # Only the short read goes into the caller's loop.
        var s = String()
        if likely(self.c[].read_short_string(s)):
            return s^
        return self._expect_string()

    @no_inline
    def _expect_string(mut self) raises DeserializationError -> String:
        return self.c[].read_string()

    def expect_optional[
        T: Base
    ](mut self) raises DeserializationError -> Optional[T]:
        if self.c[].peek() == `n`:
            self.c[].read_null()
            return Optional[T]()
        return Optional[T](_de[T](self))

    @always_inline
    def begin_seq(mut self) raises DeserializationError -> Self.SeqType:
        self.c[].expect_open(`[`)
        return {c = self.c, first = True}

    def begin_map(mut self) raises DeserializationError -> Self.MapType:
        self.c[].expect_open(`{`)
        return {
            c = self.c,
            first = True,
            seen = _KeyHashes(),
            members = self.c[].p.data.p,
        }

    @always_inline
    def begin_struct[
        T: AnyType
    ](mut self) raises DeserializationError -> Self.StructType:
        self.c[].expect_open(`{`)
        return {c = self.c, first = True, next = 0, skip = -1}

    def begin_tuple[
        field_count: Int
    ](mut self) raises DeserializationError -> Self.TupleType:
        self.c[].expect_open(`[`)
        return {c = self.c, first = True, count = field_count}

    # As the default, without a `String` for the name.
    def expect_unit_variant[
        T: AnyType, names: List[String]
    ](mut self) raises DeserializationError -> Int:
        if unlikely(self.c[].peek() != `"`):
            raise self.c[].p.shape_error("an enum case")
        return self.c[].read_tag[T, names, keyed=False]()

    def begin_enum[
        T: AnyType, arm_names: List[String]
    ](mut self) raises DeserializationError -> Self.EnumType:
        ref c = self.c[]
        c.expect_open(`{`)
        # A tag that is no object key is malformed JSON, as `Value` reports
        # it; an empty object is well-formed but holds no tag.
        var b = c.peek()
        if unlikely(b != `"`):
            if b == `}`:
                raise expected_enum_tag(b)
            raise c.p.key_error()
        return {
            c = self.c,
            idx = c.read_tag[T, arm_names, keyed=True](),
        }

    def raw_bytes[
        kind: RawKind
    ](mut self) raises DeserializationError -> Span[Byte, ImmUntrackedOrigin]:
        # A container is captured by its brackets alone (`skip_container`);
        # a scalar, one token, by the `Parser`'s extractors, which validate
        # it. What they pass is ASCII, but for a string: a plain one takes
        # one scan here instead, which says whether it needs its UTF-8
        # checked, as `read_string` does.
        ref c = self.c[]
        var b = c.peek()
        comptime if (
            kind == RawKind.Any or kind == RawKind.Map or kind == RawKind.Seq
        ):
            comptime if kind == RawKind.Map:
                if unlikely(b != `{`):
                    raise c.p.shape_error("an object")
            elif kind == RawKind.Seq:
                if unlikely(b != `[`):
                    raise c.p.shape_error("an array")
            if b == `{` or b == `[`:
                return rebind[Span[Byte, ImmUntrackedOrigin]](
                    c.skip_container()
                )
        var start = c.p.data.p
        comptime if kind == RawKind.Integer:
            _ = c.p.expect_int_bytes()
        elif kind == RawKind.Float:
            _ = c.p.expect_float_bytes()
        else:
            # `Str`, or `Any` on a scalar (every `Map`/`Seq` returned
            # above). Anything but a quote where a string was requested is
            # a kind mismatch.
            if b == `"`:
                var hi: UInt64 = 0
                var stop = scan_plain(start.unsafe_offset(1), c.p.data.end, hi)
                if likely(stop < c.p.data.end and stop[] == `"`):
                    c.p.data.p = stop.unsafe_offset(1)
                else:
                    # Escaped or malformed: the `Parser`'s, checked whole.
                    _ = c.p.expect_string_bytes()
                    hi = 1
                comptime if Self.options.validate_utf8:
                    if hi != 0:
                        _check_utf8(
                            start, ptr_dist(start, c.p.data.p), c.p.data.end
                        )
            elif kind == RawKind.Str:
                raise c.p.shape_error("a string")
            else:
                c.skip_value()
        c.check_glued()
        return rebind[Span[Byte, ImmUntrackedOrigin]](
            Span(unsafe_ptr=start, length=ptr_dist(start, c.p.data.p))
        )

    def deserialize_any(mut self) raises DeserializationError -> Value:
        # The value's UTF-8 is checked once it is read, but for a string
        # with escapes, which the `Parser` checks before it decodes it.
        ref c = self.c[]
        _ = c.peek()
        var start = c.p.data.p
        var v = c.p.parse_value()
        c.check_glued()
        comptime if Self.options.validate_utf8:
            _check_utf8(start, ptr_dist(start, c.p.data.p), c.p.data.end)
        return v^


def from_json[
    o: ImmOrigin,
    //,
    T: Movable & Deinitable,
    options: ParseOptions = ParseOptions(),
](s: StringSpan[o], out result: T) raises DeserializationError:
    """Deserializes `s` into `T` through emberserde's framework, driven by
    `EmberJsonDeserializer`.

    Parameters:
        T: The type to deserialize into.
        options: The parsing options handed to the underlying `Parser`.
            This is reflection's `ParseOptions` channel -- the deserializer
            is already parameterized on them, so `ignore_unicode`,
            `strict_mode` and friends reach the parser from here.

    Args:
        s: The input JSON text.

    Returns:
        The deserialized value.

    Raises:
        `DeserializationError` if `s` is not valid JSON, does not match
        the shape of `T`, or carries non-whitespace content after the
        root value.
    """
    result = from_json_bytes[T, options](s.as_bytes())


def from_json_bytes[
    o: ImmOrigin,
    //,
    T: Movable & Deinitable,
    options: ParseOptions = ParseOptions(),
](b: Span[Byte, o], out result: T) raises DeserializationError:
    """`from_json` over bytes, such as a span `Lazy` captured."""
    var c = EmberJsonCursor[o, options](b)
    var d = EmberJsonDeserializer(c=Pointer(to=c))
    result = deserialize[T](d)
    # Nothing but whitespace after the root.
    _ = c.peek()
    if unlikely(c.p.has_more()):
        raise trailing_content(c.p.data.p, c.p.bytes_remaining())
