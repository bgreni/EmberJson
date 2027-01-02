from .value import Value, Null
from .array import Array
from .object import Object
from .utils import write, PaddedBuffer, PAD_INPUT_THRESHOLD
from std.builtin.rebind import rebind_var as _rebind_var

# `from_json` / `to_json` below are the whole public JSON surface. They
# drive emberserde's format-agnostic framework over the same hand-written
# `Parser`, specializing on `Value` at compile time.
#
# `emberjson._serde` stays PRIVATE and is imported here under `_`-prefixed
# names. It is the format layer: its `from_json` checks UTF-8 as it reads,
# but only the public one reports a UTF-8 error ahead of any other.
from ._deserialize import (
    Parser,
    ParseOptions,
    minify,
    StrictOptions,
    parse_root as _parse_root,
)

from ._serde import (
    from_json as _from_json,
    to_json as _to_json,
    DefaultIndent,
)
from ._serde.serializer import _is_json_whitespace
from ._deserialize._errors import invalid_utf8
from .jsonl import read_lines, write_lines
from .traits import JsonValue
from ._pointer import PointerIndex

from .lazy import (
    Lazy,
    LazyString,
    LazyInt,
    LazyUInt,
    LazyFloat,
    LazyValue,
)

from ._deserialize.query import parse_pointer, try_parse_pointer
from ._utf8 import is_valid_utf8

from .schema import (
    coerce_int,
    coerce_uint,
    coerce_float,
    coerce_string,
)

# emberserde's field annotations and checks, so
# `@__annotation(Rename("b"), Range(0, 10))` needs only the `emberjson`
# import.
from emberserde import (
    Alias,
    AnyOf,
    Default,
    Enum,
    Eq,
    FieldCheck,
    NonEmpty,
    NoneOf,
    Not,
    OneOf,
    Range,
    Rename,
    RenameAll,
    RenamePolicy,
    SerializeWith,
    Size,
    Skip,
    Transform,
    Unique,
    Validate,
    clamp,
)

# Typed errors that the public API (`from_json`, `try_from_json`,
# `to_json`, `to_json_pretty`) raises instead of a bare `Error` (see the
# definitions below). Re-exported so a caller can write
# `from emberjson import DeserializationError` without reaching into
# `emberserde` directly.
from emberserde.error import (
    DeserializationError,
    DerErrorKind,
    SerializationError,
    SerErrorKind,
)


def from_json[
    o: ImmOrigin,
    //,
    T: Movable & Deinitable,
    options: ParseOptions = ParseOptions(),
](s: StringSpan[o], out result: T) raises DeserializationError:
    """Deserializes JSON text into `T`.

    The single deserialization entry point. `T` selects the strategy at
    compile time:

    - `Value` -- the hand-written recursive-descent parser, into the
      mutable `Value` union.
    - anything else -- emberserde's reflection framework, driven by
      `EmberJsonDeserializer` in a single pass over the input, with the
      same hand-written `Parser` reading numbers and raising errors.

    UTF-8 is validated on every strategy: the whole input before a `Value`
    parse, and piece by piece during a typed one (each string holding a
    non-ASCII byte, and the whole span of a `Value` field or a `Lazy`
    array/object capture). Input that is both malformed and not
    UTF-8 reports the UTF-8 error either way.
    `ParseOptions(validate_utf8=False)` skips the check for trusted input.

    Parameters:
        T: The type to deserialize into.
        options: The parsing options to be applied.

    Args:
        s: The input JSON text.

    Returns:
        The deserialized value.

    Raises:
        `DeserializationError` if `s` is not valid UTF-8, is not valid
        JSON, or does not match the shape of `T`.
    """
    comptime if T == Value:
        comptime if options.validate_utf8:
            if not is_valid_utf8(s):
                raise invalid_utf8()
        result = _rebind_var[T](_parse_root[options](s.as_bytes()))
    else:
        # NOTE: the reflection branch must stay UNPADDED: a `PaddedBuffer`
        # is a local that does not outlive the call, so every borrowing
        # type (`Lazy`, `LazyString`, ...) would dangle. `EmberJsonCursor`
        # reads the caller's own buffer, and its `Parser` cannot be built
        # with `_assume_padded` options over it.
        try:
            result = _from_json[T, options](s)
        except e:
            # The cursor checks UTF-8 as it reaches each string, so
            # whatever stopped the parse may sit before bytes that are not
            # UTF-8, which is the error to report.
            comptime if options.validate_utf8:
                if not is_valid_utf8(s):
                    raise invalid_utf8()
            raise e^


def try_from_json[
    o: ImmOrigin,
    //,
    T: Movable & Deinitable,
    options: ParseOptions = ParseOptions(),
](s: StringSpan[o]) -> Optional[T]:
    """Deserializes JSON text into `T`, or `None` on any failure.

    Parameters:
        T: The type to deserialize into.
        options: The parsing options to be applied, exactly as on
            `from_json`.

    Args:
        s: The input JSON text.

    Returns:
        The deserialized value, or `None` if `s` could not be
        deserialized into `T`.
    """
    try:
        return from_json[T, options](s)
    except:
        return {}


# ===============================================
# `to_json` / `to_json_pretty`
# ===============================================
#
# The unified serialization entry points: `Value`, `Array`, `Object` and
# reflected structs all ride emberserde's `Serializable` framework via
# `emberjson._serde.to_json`.


def to_json[
    T: AnyType, //, pretty: Bool = False, indent: String = DefaultIndent
](value: T, out output: String) raises SerializationError:
    """Serializes `value` to JSON text.

    The single serialization entry point, over emberserde's reflection
    framework, which covers `Value`, `Array` and `Object` through their
    own `Serializable` implementations.

    Parameters:
        T: The type to serialize.
        pretty: Pretty-prints the output if True, else uses a condensed
            representation.
        indent: The string one nesting level costs when `pretty`.

    Args:
        value: The value to serialize.

    Returns:
        The JSON text representation of `value`.

    Raises:
        `SerializationError` if `value` cannot be serialized.
    """
    comptime assert _is_json_whitespace(
        indent
    ), "`indent` must contain only JSON whitespace (space, tab, LF, CR)"
    output = _to_json[pretty=pretty, indent=indent](value)


def to_json_pretty[
    T: AnyType, //, indent: String = DefaultIndent
](value: T, out output: String) raises SerializationError:
    """Serializes `value` to indented JSON text.

    A wrapper rather than a parameter-bound alias on purpose: binding a
    parameter on an alias leaves it a generator type, so
    `to_json_pretty(v)` would not call and every use would need
    `to_json_pretty[](v)`.

    Parameters:
        T: The type to serialize.
        indent: The string one nesting level costs. A comptime parameter,
            so `to_json_pretty[indent="\\t"](v)` picks tabs.

    Args:
        value: The value to serialize.

    Returns:
        The indented JSON text representation of `value`.

    Raises:
        `SerializationError` if `value` cannot be serialized.
    """
    comptime assert _is_json_whitespace(
        indent
    ), "`indent` must contain only JSON whitespace (space, tab, LF, CR)"
    output = to_json[pretty=True, indent=indent](value)
