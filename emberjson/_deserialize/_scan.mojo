"""Raw byte scanners for the single-pass readers: the reflection cursor
(`emberjson/_serde/deserializer.mojo`) and `parse_pointer`.

Each takes a position and the end of the input as plain pointers and returns
the new position, so a caller keeps its own state in registers and nothing
of it escapes into a call. The input is the caller's own buffer, unpadded:
no scanner reads at or past `end`, and only `closing_quote` reads before `p`
(back to the string's opening quote at most). Every wide load is gated on
the bytes left, and the last few bytes of an input are read one at a time.

The first word of a string is scanned as 8 bytes (SWAR; little-endian, as
every supported target is). Whitespace, longer strings and brackets are
scanned 16 bytes at a time with vector compares, written once
for every target.
"""

from std.bit import count_trailing_zeros, pop_count
from std.memory.unsafe import bitcast
from std.sys.intrinsics import unlikely, likely

from emberjson.constants import ` `, `"`, `\\`, `{`, `}`, `[`, `\n`, `\r`, `u`
from emberjson.utils import BytePtr, is_space, lut
from emberserde.error import DeserializationError
from ._errors import unexpected_eof, invalid_value, too_deep
from ._parser_helper import (
    ptr_dist,
    _TOKEN_END_OK,
    _ESCAPE_DECODE,
    decode_codepoint,
)

comptime _ONES: UInt64 = 0x1111111111111111
comptime _LO7: UInt64 = 0x7F7F7F7F7F7F7F7F
comptime _HI: UInt64 = 0x8080808080808080
comptime _U8x16 = SIMD[DType.uint8, 16]


@always_inline
def _load64(p: BytePtr) -> UInt64:
    """Safety: 8 bytes at `p` are readable."""
    return p.unsafe_bitcast[UInt64]()[]


# ===----------------------------------------------------------------------===#
# Whitespace
# ===----------------------------------------------------------------------===#


@always_inline
def _non_space(p: BytePtr) -> UInt64:
    """The lanes of the 16 bytes at `p` that are not JSON whitespace, as
    `_nibbles`.

    Safety: 16 bytes at `p` are readable.
    """
    var v = p.unsafe_load[width=16]()
    # `\\t` and `\\r` differ in bit 2 alone, and no other byte maps onto `\\r`.
    return ~_nibbles(v.eq(` `) | v.eq(`\n`) | (v | 4).eq(`\r`))


def skip_ws_run[o: ImmOrigin](var p: BytePtr[o], end: BytePtr[o]) -> BytePtr[o]:
    """The first byte at or after `p` that is not JSON whitespace, or `end`."""
    # Bounds: a 16-byte load at `p` needs `end - p >= 16`. (The interpreter
    # cannot run vector loads; comptime parses go on bytewise.)
    while not __is_run_in_comptime_interpreter and ptr_dist(p, end) >= 16:
        var stops = _non_space(p)
        if stops != 0:
            return p.unsafe_offset(Int(count_trailing_zeros(stops)) >> 2)
        p = p.unsafe_offset(16)
    while p < end and is_space(p[]):
        p = p.unsafe_offset(1)
    return p


@always_inline
def _run_is(at: BytePtr, end: BytePtr, var stops: UInt64, n: Int) -> Bool:
    """Whether the whitespace at `at` is `n` bytes long, given its first 16
    bytes' `_non_space`. (False, too, for a run of 16 or more that ends
    within 16 bytes of the input's end.)"""
    var i = 0
    if n >= 16:
        # Bounds: the loads below end by `at + n + 16`.
        if ptr_dist(at, end) < n + 16:
            return False
        while i + 16 <= n:
            if stops != 0:
                return False
            i += 16
            stops = _non_space(at.unsafe_offset(i))
    # Of the lanes up to the one where the run should stop, only that one
    # is no space: the shift drops those after it.
    return stops << UInt64(60 - 4 * (n - i)) == UInt64(0xF) << 60


@no_inline
def skip_ws_guess[
    o: ImmOrigin
](at: BytePtr[o], end: BytePtr[o], depth: Int, mut memo: UInt64) -> BytePtr[o]:
    """`skip_ws_run(at, end)`, trying first that the run is as long as the
    last one at this nesting depth, or else as the last at the depth
    outside it: the run a pretty-printed document repeats before each
    member at one depth, and the shorter one before the bracket that closes
    it. `memo` holds those lengths, a byte for each depth mod 8. Only the
    length is guessed, so tabs, `\\r\\n` and blank lines are guessed as well
    as spaces are.

    The gain is not the bytes it saves reading. A parse is one long chain
    of "where does the next token start", and a run that is scanned puts
    its whole scan on that chain; a run that is guessed does not, since
    the guess does not depend on the bytes and checking it is off to the
    side. Runs of random lengths are never guessed, and always pay for it.

    Out of line and over scalars only: this is the cursor's whitespace slow
    path, and a call that took the cursor would force it into memory around
    every token it reads.
    """
    # Bounds: a 16-byte load at `at` needs `end - at >= 16`.
    if __is_run_in_comptime_interpreter or ptr_dist(at, end) < 16:
        return skip_ws_run(at, end)
    var stops = _non_space(at)
    var slot = UInt64((depth & 7) << 3)
    var guess = Int((memo >> slot) & 0xFF)
    if likely(_run_is(at, end, stops, guess)):
        return at.unsafe_offset(guess)
    var outer = Int((memo >> ((slot - 8) & 63)) & 0xFF)
    if _run_is(at, end, stops, outer):
        return at.unsafe_offset(outer)
    var next = skip_ws_run(at, end)
    # Learnt unless it starts with a space: such a run pads a line (before
    # a `:`, or at its end) and says nothing of the next line's indent. Kept
    # in a byte: a length that does not fit is only a guess that will not
    # hold.
    var kept = UInt64(0 if at[] == ` ` else 0xFF)
    memo = (memo & ~(kept << slot)) | (
        (UInt64(ptr_dist(at, next)) & kept) << slot
    )
    return next


# ===----------------------------------------------------------------------===#
# Strings
# ===----------------------------------------------------------------------===#


@always_inline
def _nibbles(m: SIMD[DType.bool, 16]) -> UInt64:
    """Four bits for each lane of `m`, lane 0 lowest, all set when the lane
    is: the 16 lanes as one integer, so the first that is set is found
    with a count of trailing zeros. A narrowing shift: one instruction on
    aarch64, where a mask of one bit per lane costs several, and two on
    x86."""
    var bytes = m.select(_U8x16(0xFF), _U8x16(0))
    return bitcast[DType.uint64, 1](
        (bitcast[DType.uint16, 8](bytes) >> 4).cast[DType.uint8]()
    )


@always_inline
def scan_plain[
    o: ImmOrigin
](p: BytePtr[o], end: BytePtr[o], mut hi: UInt64) -> BytePtr[o]:
    """The first byte in `[p, end)` that is a `"`, a `\\` or a control byte
    (below 0x20), or `end`: where a string's plain run stops. `hi` becomes
    non-zero when a byte before it is not ASCII, so only such strings need
    their UTF-8 checked.

    The first 8 bytes are scanned inline, as one word: most keys and many
    values end inside it, and the result stays in the general registers,
    where the next token's position is waiting on it. Longer runs, and the
    last bytes of the input, go out of line.
    """
    # Bounds: an 8-byte load at `p` needs `end - p >= 8`.
    if unlikely(ptr_dist(p, end) < 8):
        return _scan_plain_tail(p, end, hi)
    var w = _load64(p)
    var quote = w ^ 0x2222222222222222
    var escape = w ^ 0x5C5C5C5C5C5C5C5C
    # Bit 7 of each byte that stops the run. Each term has bit 7 set where
    # its byte does not: adding 0x7F to the low seven bits carries into it
    # unless they are zero (0x60: unless they are below 0x20), and no add
    # carries out of its byte, so every byte is judged exactly.
    var stop = (
        ~(
            (((quote & _LO7) + _LO7) | quote)
            & (((escape & _LO7) + _LO7) | escape)
            & (((w & _LO7) + 0x6060606060606060) | w)
        )
        & _HI
    )
    # The bytes before the first stop (all eight when there is none).
    hi |= w & ((stop & (0 - stop)) - 1) & _HI
    if likely(stop != 0):
        return p.unsafe_offset(Int(count_trailing_zeros(stop)) >> 3)
    return _scan_plain_long(p.unsafe_offset(8), end, hi)


@no_inline
def _scan_plain_long[
    o: ImmOrigin
](var p: BytePtr[o], end: BytePtr[o], mut hi: UInt64) -> BytePtr[o]:
    """`scan_plain` past its first word, 16 bytes at a time. The code is
    the same on every target: vector compares and a narrowing shift."""
    # The chunks passed whole, ORed: one test for a non-ASCII byte in them.
    var passed = _U8x16(0)
    # Bounds: a 16-byte load at `p` needs `end - p >= 16`. (The interpreter
    # cannot run vector loads; comptime parses go on bytewise.)
    while not __is_run_in_comptime_interpreter and ptr_dist(p, end) >= 16:
        var v = p.unsafe_load[width=16]()
        var stops = _nibbles(v.eq(`"`) | v.eq(`\\`) | v.lt(0x20))
        if stops != 0:
            # And the lanes before the first stop.
            hi |= _nibbles(passed.ge(0x80)) | (
                _nibbles(v.ge(0x80)) & ((stops & (0 - stops)) - 1)
            )
            return p.unsafe_offset(Int(count_trailing_zeros(stops)) >> 2)
        passed |= v
        p = p.unsafe_offset(16)
    hi |= _nibbles(passed.ge(0x80))
    return _scan_plain_tail(p, end, hi)


@no_inline
def _scan_plain_tail[
    o: ImmOrigin
](var p: BytePtr[o], end: BytePtr[o], mut hi: UInt64) -> BytePtr[o]:
    """`scan_plain` bytewise, for the last bytes of the input."""
    while p < end:
        var c = p[]
        if c == `"` or c == `\\` or c < 0x20:
            return p
        hi |= UInt64(c & 0x80)
        p = p.unsafe_offset(1)
    return p


def scan_escaped[
    o: ImmOrigin
](var p: BytePtr[o], end: BytePtr[o], mut hi: UInt64) -> BytePtr[o]:
    """The quote that closes the string whose content goes on at `p`, its
    escapes checked on the way. Or `end`, when an error comes first: a
    control byte, an escape that names nothing, a `\\u` escape that does
    not decode, the end of the input. `hi` is `scan_plain`'s."""
    while True:
        p = scan_plain(p, end, hi)
        if unlikely(p >= end):
            return end
        var c = p[]
        if c == `"`:
            return p
        # Bounds: a backslash needs the byte after it.
        if unlikely(c != `\\` or ptr_dist(p, end) < 2):
            return end
        c = p[unsafe_offset=1]
        p = p.unsafe_offset(2)
        if c == `u`:
            try:
                _ = decode_codepoint(p, end)
            except:
                return end
        elif unlikely(lut[_ESCAPE_DECODE](Int(c)) == 0):
            return end


def closing_quote[
    o: ImmOrigin
](var p: BytePtr[o], end: BytePtr[o], mut hi: UInt64) -> BytePtr[o]:
    """The quote that closes the string whose content goes on at `p`: the
    first with an even number of backslashes before it, each pair of which
    is one escaped. Or `end`, when a control byte or the end of the input
    comes first. The escapes themselves are not looked at. `hi` is
    `scan_plain`'s.

    Safety:
        The string's opening quote is before `p`.
    """
    while True:
        # Bounds: a 16-byte load at `p` needs `end - p >= 16`.
        if not __is_run_in_comptime_interpreter and ptr_dist(p, end) >= 16:
            var v = p.unsafe_load[width=16]()
            var quotes = _nibbles(v.eq(`"`))
            # The lanes before the first quote (all sixteen without one).
            var before = (quotes & (0 - quotes)) - 1
            hi |= _nibbles(v.ge(0x80)) & before
            if unlikely(_nibbles(v.lt(0x20)) & before != 0):
                return end
            if quotes == 0:
                p = p.unsafe_offset(16)
                continue
            p = p.unsafe_offset(Int(count_trailing_zeros(quotes)) >> 2)
        else:
            while p < end and p[] != `"`:
                if unlikely(p[] < 0x20):
                    return end
                hi |= UInt64(p[] & 0x80)
                p = p.unsafe_offset(1)
            if p >= end:
                return end
        var last = p.unsafe_offset(-1)
        while last[] == `\\`:
            last = last.unsafe_offset(-1)
        if ptr_dist(last, p) & 1 == 1:
            return p
        p = p.unsafe_offset(1)


# ===----------------------------------------------------------------------===#
# Skipping values unread
#
# For a `Lazy` capture, `parse_pointer`'s navigation and the re-read of an
# object's earlier keys when a key's hash repeats: the extent of a value
# by its delimiters alone. Nothing inside is validated -- whoever reads the
# bytes later does that -- except that a backslash outside a string, which
# no JSON holds and which would otherwise change how the quotes after it
# pair up, is rejected.
# ===----------------------------------------------------------------------===#


def skip_string_raw[
    o: ImmOrigin
](p: BytePtr[o], end: BytePtr[o]) raises DeserializationError -> BytePtr[o]:
    """One past the quote that closes the string opening at `p`. A backslash
    hides the byte after it; nothing else inside is looked at."""
    var hi: UInt64 = 0
    var q = p.unsafe_offset(1)
    while True:
        # Past `end` (an escape on the last byte) the scan reads nothing.
        q = scan_plain(q, end, hi)
        if unlikely(q >= end):
            raise unexpected_eof()
        var c = q[]
        if c == `"`:
            return q.unsafe_offset(1)
        q = q.unsafe_offset(2 if c == `\\` else 1)


def skip_container_raw[
    o: ImmOrigin
](
    var p: BytePtr[o], end: BytePtr[o], budget: Int
) raises DeserializationError -> BytePtr[o]:
    """One past the bracket that closes the array or object opening at `p`,
    found by counting brackets outside strings (`[` and `{` alike, so
    mismatched pairs are not noticed), at most `budget` levels deep.

    16 bytes at a time: the parity of a chunk's quotes so far, carried over
    from the chunk before, masks the brackets inside strings. A chunk
    holding a backslash, and the last bytes of the input, are walked
    bytewise.
    """
    var depth = 0
    var in_string = False
    while True:
        # The interpreter cannot run vector loads; comptime walks bytewise.
        if not __is_run_in_comptime_interpreter:
            # Bounds: a 16-byte load at `p` needs `end - p >= 16`.
            while ptr_dist(p, end) >= 16:
                var v = p.unsafe_load[width=16]()
                # `[` and `]` are `{` and `}` with bit 5 clear, and no other
                # byte maps onto either.
                var folded = v | 0x20
                var is_quote = v.eq(`"`)
                var is_open = folded.eq(`{`)
                var is_close = folded.eq(`}`)
                var is_escape = v.eq(`\\`)
                if not (is_quote | is_open | is_close | is_escape).reduce_or():
                    p = p.unsafe_offset(16)
                    continue
                if is_escape.reduce_or():
                    break
                # One bit per byte (in `_nibbles`' layout). The multiply
                # sums the quote bits up to and including each byte, and the
                # sum's low bit says whether that byte is inside a string
                # (its opening quote counts, its closing quote does not).
                # Only the sixteenth sum can reach 16, and it carries out.
                var inside = ((_nibbles(is_quote) & _ONES) * _ONES) & _ONES
                if in_string:
                    inside ^= _ONES
                in_string = inside >> 60 != 0
                var opens = _nibbles(is_open) & _ONES & ~inside
                var closes = _nibbles(is_close) & _ONES & ~inside
                var n_open = Int(pop_count(opens))
                var n_close = Int(pop_count(closes))
                if likely(n_close < depth and depth + n_open <= budget):
                    # Neither bound can be met inside this chunk.
                    depth += n_open - n_close
                else:
                    var brackets = opens | closes
                    while brackets != 0:
                        var bit = brackets & (0 - brackets)
                        if opens & bit != 0:
                            depth += 1
                            if unlikely(depth > budget):
                                raise too_deep()
                        else:
                            depth -= 1
                            if depth == 0:
                                return p.unsafe_offset(
                                    (Int(count_trailing_zeros(bit)) >> 2) + 1
                                )
                        brackets ^= bit
                p = p.unsafe_offset(16)

        if unlikely(p >= end):
            raise unexpected_eof()
        var stop = p.unsafe_offset(min(16, ptr_dist(p, end)))
        while p < stop:
            var c = p[]
            if in_string:
                if c == `\\`:
                    # Hides the next byte; past `stop` the loops just end.
                    p = p.unsafe_offset(1)
                elif c == `"`:
                    in_string = False
            elif c == `"`:
                in_string = True
            elif unlikely(c == `\\`):
                raise invalid_value(c)
            elif (c | 0x20) == `{`:
                depth += 1
                if unlikely(depth > budget):
                    raise too_deep()
            elif (c | 0x20) == `}`:
                depth -= 1
                if depth == 0:
                    return p.unsafe_offset(1)
            p = p.unsafe_offset(1)


def hop_value[
    o: ImmOrigin
](p: BytePtr[o], end: BytePtr[o]) raises DeserializationError -> BytePtr[o]:
    """One past the value at `p`: a string by its quotes, an array or object
    by its brackets, and anything else as the run of bytes up to the next
    one that ends a token. A byte that starts no value (a stray `,`, say)
    is passed as a run of one: what follows it is for the caller to judge."""
    if unlikely(p >= end):
        raise unexpected_eof()
    var c = p[]
    if c == `"`:
        return skip_string_raw(p, end)
    if c == `{` or c == `[`:
        return skip_container_raw(p, end, Int.max)
    var q = p
    while q < end and not lut[_TOKEN_END_OK](Int(q[])):
        if unlikely(q[] == `\\`):
            raise invalid_value(q[])
        q = q.unsafe_offset(1)
    return q if q != p else p.unsafe_offset(1)
