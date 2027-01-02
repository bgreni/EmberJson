from .value import Value
from .utils import write
from std.collections import List
from .object import Object
from .array import Array
from std.sys.intrinsics import unlikely


def parse_int(s: String) raises -> Int:
    # Decimal digits only; overflow is detected before the multiply so a wrap
    # can never land on a plausible-looking positive value.
    if s == "":
        raise Error("Empty string is not an integer")
    var bytes = s.as_bytes()
    if len(bytes) > 19:
        raise Error("Integer overflow parsing JSON pointer ref")
    var res = 0
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < 48 or b > 57:
            raise Error("Invalid integer: " + s)
        var d = Int(b - 48)
        if res > (Int.max - d) // 10:
            raise Error("Integer overflow parsing JSON pointer ref")
        res = res * 10 + d
    return res


def unescape(token: StringSpan) raises -> String:
    """RFC 6901 §3: `~1` → `/`, `~0` → `~`, in that order of evaluation;
    any other `~` is a syntax error. Bytes between escapes are copied as
    runs so multi-byte UTF-8 sequences stay intact (a `~` is ASCII, so it can
    never split one)."""
    if "~" not in token:
        return String(token)

    var out = String()
    var bytes = token.as_bytes()
    var start = 0
    var i = 0
    while i < len(bytes):
        if bytes[i] != 126:  # not '~'
            i += 1
            continue
        if i > start:
            out.write(token[byte=start:i])
        if i + 1 >= len(bytes):
            raise Error(
                "Invalid JSON Pointer escape: trailing '~' in token '"
                + String(token)
                + "'"
            )
        var next = bytes[i + 1]
        if next == 49:  # '1'
            out.write("/")
        elif next == 48:  # '0'
            out.write("~")
        else:
            raise Error(
                "Invalid JSON Pointer escape: '~' must be followed by '0' or"
                " '1' in token '"
                + String(token)
                + "'"
            )
        i += 2
        start = i
    if start < len(bytes):
        out.write(token[byte = start : len(bytes)])
    return out^


union PointerToken(Copyable):
    """One reference token of a JSON Pointer: an array index if it is spelled
    like one, else an object key."""

    case key(String)
    case index(Int)

    def to_key(self) -> String:
        """The token as an object key; an index is its decimal spelling."""
        match self:
            case .key(ref key):
                return key
            case .index(index):
                return String(index)


struct PointerIndex(Copyable, Movable):
    var tokens: List[PointerToken]

    @implicit
    def __init__(out self, path: String) raises:
        self.tokens = List[PointerToken]()
        if path == "":
            return

        if not path.startswith("/"):
            raise Error("JSON Pointer must start with /")

        var raw_tokens = path.split("/")
        # Skip first empty element (before first /)
        for i in range(1, len(raw_tokens)):
            var raw = unescape(raw_tokens[i])

            # Try parse int
            try:
                var idx = parse_int(raw)
                # Validation rules RFC 6901
                if unlikely(idx < 0):
                    # Negative shouldn't happen from parse_int unless overflow logic wrapped?
                    # parse_int logic I wrote doesn't handle - sign, so it's always positive.
                    pass

                # Leading zero check
                if raw != "0" and raw.startswith("0"):
                    # Treat as String key, because it's invalid as Array index but valid Object key
                    self.tokens.append(PointerToken.key(raw))
                else:
                    self.tokens.append(PointerToken.index(idx))
            except:
                # Not a valid int, treat as String
                self.tokens.append(PointerToken.key(raw))

    def __init__(out self, var tokens: List[PointerToken]):
        self.tokens = tokens^

    @staticmethod
    def try_from_string(path: String) -> Optional[Self]:
        try:
            return PointerIndex(path)
        except:
            return None


def resolve_pointer(
    ref root: Value, ptr: PointerIndex
) raises -> ref[root] Value:
    if len(ptr.tokens) == 0:
        return root
    return _resolve_ref(root, ptr.tokens, 0)


def _resolve_ref(
    ref val: Value, tokens: List[PointerToken], idx: Int
) raises -> ref[val] Value:
    if idx >= len(tokens):
        return val

    match val:
        case .object(ref obj):
            var ptr = Pointer[Object](to=obj).unsafe_origin_cast[
                origin_of(val)
            ]()
            return _resolve_ref(ptr[], tokens, idx)
        case .array(ref arr):
            var ptr = Pointer[Array](to=arr).unsafe_origin_cast[
                origin_of(val)
            ]()
            return _resolve_ref(ptr[], tokens, idx)
        case _:
            pass
    match tokens[idx]:
        case .key(ref key):
            raise Error("Primitive value cannot be traversed with key: " + key)
        case .index(index):
            raise Error(
                "Primitive value cannot be traversed with index: "
                + String(index)
            )


def _resolve_ref(
    ref obj: Object, tokens: List[PointerToken], idx: Int
) raises -> ref[obj] Value:
    if unlikely(idx >= len(tokens)):
        # Unreachable: `_resolve_ref(Value)` returns before dispatching here.
        raise Error("Cannot resolve reference to Object root")

    var key = tokens[idx].to_key()
    if key in obj:
        # obj[key] returns ref [obj._data] Value
        # We need ref [obj] Value.
        # Since obj owns _data, the lifetime of _data is at least as long as obj.
        var ptr = Pointer(to=obj[key]).unsafe_origin_cast[origin_of(obj)]()
        return _resolve_ref(ptr[], tokens, idx + 1)

    raise Error("Key not found: " + key)


def _resolve_ref(
    ref arr: Array, tokens: List[PointerToken], idx: Int
) raises -> ref[arr] Value:
    if unlikely(idx >= len(tokens)):
        raise Error("Cannot resolve reference to Array root")

    var i: Int
    match tokens[idx]:
        case .index(index):
            i = index
        case .key(ref key):
            raise Error("Invalid array index: " + key)

    var arr_len = len(arr)
    if unlikely(i >= arr_len):
        raise Error("Index out of bounds")

    var ptr = Pointer(to=arr[i]).unsafe_origin_cast[origin_of(arr)]()
    return _resolve_ref(ptr[], tokens, idx + 1)
