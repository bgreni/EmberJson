from .object import Object
from .array import Array
from .utils import (
    will_overflow,
    write_escaped_string,
    ByteView,
)
from .traits import JsonValue
from ._deserialize import parse_root
from ._deserialize._errors import expected_value
from ._utf8 import is_valid_utf8
from std.sys.info import bit_width_of
from .teju import write_float
from std.os import abort
from std.python import PythonObject
from ._pointer import resolve_pointer, PointerIndex
from std.builtin.rebind import rebind_var

# emberserde's format-agnostic traits. EmberJson no longer owns a trait
# system of its own -- `Value`/`Object`/`Array`/`Null` are ordinary
# `Serializable`/`Deserializable` implementations, and the JSON *format*
# that drives them lives in `emberjson/_serde/`.
from emberserde.serialize import Serializer, Serializable
from emberserde.deserialize import (
    Deserializer,
    Deserializable,
    SelfDescribingDeserializer,
)
from emberserde.error import (
    SerializationError,
    DeserializationError,
    DerErrorKind,
)


@fieldwise_init
struct Null(JsonValue, TrivialRegisterPassable):
    """Represents "null" json value.
    Can be implicitly converted from `None`.
    """

    @always_inline
    def __eq__(self, n: Null) -> Bool:
        return True

    @always_inline
    def __ne__(self, n: Null) -> Bool:
        return False

    @always_inline
    def __bool__(self) -> Bool:
        return False

    @always_inline
    def write_to(self, mut writer: Some[Writer]):
        writer.write("null")

    @always_inline
    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("Null()")

    comptime ConversionToPythonErrorType = Error

    def to_python_object(self) raises -> PythonObject:
        return {}

    def serialize(self, mut s: Some[Serializer]) raises SerializationError:
        s.serialize_none()

    # `Null` has no wire shape of its own (no `expect_none` exists on
    # `Deserializer` — only `expect_optional`, which needs a payload type).
    # Delegating to `deserialize_any` and checking the result mirrors
    # `Value.deserialize` below; sound under the same assumption (the only
    # self-describing format in this crate declares `comptime Value = Value`).
    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        comptime assert conforms_to(
            type_of(d), SelfDescribingDeserializer
        ), "Null requires a self-describing deserializer"
        var v = rebind_var[Value](d.deserialize_any())
        if not v.is_null():
            raise expected_value("null")
        return Null()


union Value(JsonValue, Sized):
    """Top level JSON object, representing any valid JSON value.

    Read the payload with `match`:

    ```mojo
    from emberjson import Value

    var v = Value(parse_string='{"name": "ember"}')
    match v:
        case .object(ref obj):
            print(obj["name"])
        case _:
            pass
    ```
    """

    case int(Int64)
    """A JSON number that fits in a signed 64-bit integer."""
    case uint(UInt64)
    """A JSON number above `Int64.max` that fits in an unsigned 64-bit
    integer."""
    case float(Float64)
    """A JSON number with a fraction or an exponent, or an integer outside the
    `Int64` and `UInt64` ranges."""
    case string(String)
    """A JSON string."""
    case bool(Bool)
    """A JSON `true` or `false`."""
    case object(Object)
    """A JSON object."""
    case array(Array)
    """A JSON array."""
    case null()
    """A JSON `null`."""

    # `Value` is mutually recursive with `Object`/`Array` (which hold
    # `List[Value]`), so the compiler can't prove it is implicitly
    # deinitable. An explicit (empty) destructor breaks the cycle: the
    # payload is still destroyed automatically after it runs.
    def __deinit__(deinit self):
        pass

    @always_inline
    def __init__(out self):
        self = .null()

    @implicit
    @always_inline
    def __init__(out self, n: NoneType._mlir_type):
        self = .null()

    @implicit
    @always_inline
    def __init__(out self, v: Int64):
        self = .int(v)

    @implicit
    @always_inline
    def __init__(out self, v: UInt64):
        self = .uint(v)

    @implicit
    @always_inline
    def __init__(out self, v: IntLiteral):
        if v < 0:
            self = .int(Int64(v))
        elif UInt64(v) > Int64.max.cast[DType.uint64]():
            self = .uint(UInt64(v))
        else:
            self = .int(Int64(v))

    @implicit
    @always_inline
    def __init__(out self, v: Int):
        comptime assert (
            bit_width_of[DType.int]() <= bit_width_of[DType.int64]()
        ), "Cannot fit index width into 64 bits for signed integer"
        self = .int(Int64(v))

    @implicit
    @always_inline
    def __init__(out self, v: UInt):
        comptime assert (
            bit_width_of[DType.int]() <= bit_width_of[DType.uint64]()
        ), "Cannot fit index width into 64 bits for unsigned integer"
        self = .uint(UInt64(v))

    @implicit
    @always_inline
    def __init__(out self, v: Float64):
        self = .float(v)

    @implicit
    @always_inline
    def __init__(out self, var v: Object):
        self = .object(v^)

    @implicit
    @always_inline
    def __init__(out self, var v: Array):
        self = .array(v^)

    @implicit
    @always_inline
    def __init__(out self, var v: String):
        self = .string(v^)

    @always_inline
    def __init__(out self, *, parse_string: String) raises:
        """Parse JSON document from a string.

        Args:
            parse_string: The string to parse.

        Raises:
            If the string represents an invalid JSON document.
        """
        self = Self(parse_bytes=StringSpan(parse_string).as_bytes())

    @always_inline
    def __init__(out self, *, parse_bytes: ByteView[mut=False, ...]) raises:
        """Parse JSON document from bytes.

        Args:
            parse_bytes: The bytes to parse.

        Raises:
            If the bytes represent an invalid JSON document.
        """
        # Default options: UTF-8 validation is on (see ParseOptions).
        if not is_valid_utf8(parse_bytes):
            raise Error("Invalid UTF-8 in input")
        self = parse_root(parse_bytes)

    @implicit
    @always_inline
    def __init__(out self, var v: StringLiteral):
        self = .string(String(v))

    @implicit
    @always_inline
    def __init__(out self, v: Null):
        self = .null()

    @implicit
    @always_inline
    def __init__(out self, v: Bool):
        self = .bool(v)

    def __init__(
        out self,
        var keys: List[String],
        var values: List[Value],
        __dict_literal__: NoneType,
    ):
        assert len(keys) == len(
            values
        ), "Keys and values must have the same length"
        var obj = Object()
        for i in range(len(keys)):
            obj[keys[i]] = values[i].copy()
        self = .object(obj^)

    def __init__(out self, var *values: Value, __list_literal__: NoneType):
        var arr = Array()
        for val in values:
            arr.append(val.copy())
        self = .array(arr^)

    def __eq__(self, other: Self) -> Bool:
        # Integers compare by value across the signed/unsigned cases.
        match self:
            case .int(a):
                match other:
                    case .int(b):
                        return a == b
                    case .uint(b):
                        return a >= 0 and UInt64(a) == b
                    case _:
                        return False
            case .uint(a):
                match other:
                    case .uint(b):
                        return a == b
                    case .int(b):
                        return b >= 0 and UInt64(b) == a
                    case _:
                        return False
            case .float(a):
                match other:
                    case .float(b):
                        return a == b
                    case _:
                        return False
            case .string(ref a):
                match other:
                    case .string(ref b):
                        return a == b
                    case _:
                        return False
            case .bool(a):
                match other:
                    case .bool(b):
                        return a == b
                    case _:
                        return False
            case .object(ref a):
                match other:
                    case .object(ref b):
                        return a == b
                    case _:
                        return False
            case .array(ref a):
                match other:
                    case .array(ref b):
                        return a == b
                    case _:
                        return False
            case .null():
                return other.is_null()

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __len__(self) -> Int:
        match self:
            case .array(ref arr):
                return len(arr)
            case .object(ref obj):
                return len(obj)
            case .string(ref s):
                return s.byte_length()
            case _:
                return -1

    def __contains__(self, v: Value) raises -> Bool:
        match self:
            case .array(ref arr):
                return v in arr
            case .object(ref obj):
                match v:
                    case .string(ref key):
                        return key in obj
                    case _:
                        raise Error("expected string key")
            case _:
                raise Error("expected an array or object")

    def __getitem__(ref self, ind: Some[Indexer]) raises -> ref[self] Value:
        match self:
            case .array(ref arr):
                return Pointer(to=arr[ind]).unsafe_origin_cast[
                    origin_of(self)
                ]()[]
            case _:
                raise Error("Expected numerical index for array")

    def __getitem__(ref self, key: String) raises -> ref[self] Value:
        match self:
            case .object(ref obj):
                return Pointer(to=obj[key]).unsafe_origin_cast[
                    origin_of(self)
                ]()[]
            case _:
                raise Error("Expected string key for object")

    def __bool__(self) -> Bool:
        match self:
            case .int(i):
                return Bool(i)
            case .uint(u):
                return Bool(u)
            case .float(f):
                return Bool(f)
            case .string(ref s):
                return Bool(s)
            case .bool(b):
                return b
            case .object(ref obj):
                return Bool(obj)
            case .array(ref arr):
                return Bool(arr)
            case .null():
                return False

    @always_inline
    def is_int(self) -> Bool:
        match self:
            case .int(_):
                return True
            case _:
                return False

    @always_inline
    def is_uint(self) -> Bool:
        match self:
            case .uint(_):
                return True
            case _:
                return False

    @always_inline
    def is_float(self) -> Bool:
        match self:
            case .float(_):
                return True
            case _:
                return False

    @always_inline
    def is_string(self) -> Bool:
        match self:
            case .string(_):
                return True
            case _:
                return False

    @always_inline
    def is_bool(self) -> Bool:
        match self:
            case .bool(_):
                return True
            case _:
                return False

    @always_inline
    def is_object(self) -> Bool:
        match self:
            case .object(_):
                return True
            case _:
                return False

    @always_inline
    def is_array(self) -> Bool:
        match self:
            case .array(_):
                return True
            case _:
                return False

    @always_inline
    def is_null(self) -> Bool:
        match self:
            case .null():
                return True
            case _:
                return False

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .int(i):
                writer.write(i)
            case .uint(u):
                writer.write(u)
            case .float(f):
                write_float(f, writer)
            case .string(ref s):
                write_escaped_string(s, writer)
            case .bool(b):
                writer.write("true") if b else writer.write("false")
            case .object(ref obj):
                writer.write(obj)
            case .array(ref arr):
                writer.write(arr)
            case .null():
                writer.write("null")

    def write_repr_to(self, mut writer: Some[Writer]):
        match self:
            case .int(i):
                i.write_repr_to(writer)
            case .uint(u):
                u.write_repr_to(writer)
            case .float(f):
                f.write_repr_to(writer)
            case .string(ref s):
                s.write_repr_to(writer)
            case .bool(b):
                b.write_repr_to(writer)
            case .object(ref obj):
                obj.write_repr_to(writer)
            case .array(ref arr):
                arr.write_repr_to(writer)
            case .null():
                Null().write_repr_to(writer)

    def serialize(self, mut s: Some[Serializer]) raises SerializationError:
        match self:
            case .int(i):
                s.serialize_number(i)
            case .uint(u):
                s.serialize_number(u)
            case .float(f):
                s.serialize_number(f)
            case .string(ref str):
                s.serialize_string(str)
            case .bool(b):
                s.serialize_bool(b)
            case .object(ref obj):
                # One source of truth: `Object.serialize` already knows how
                # to drive `begin_map`/`serialize_key`/`serialize_value`/
                # `end` -- don't duplicate that loop here.
                obj.serialize(s)
            case .array(ref arr):
                arr.serialize(s)
            case .null():
                s.serialize_none()

    # A self-describing format (the only kind EmberJson's `_serde` layer
    # ships) can hand back a `Value` for any wire shape without a type hint,
    # so a bare `deserialize[Value](d)` just asks for that directly. Mirrors
    # `emberserde/test/deserialize/test_self_describing.mojo`'s `TinyValue`
    # and `emberserde/test/_json_format.mojo`'s `JsonValue`.
    @staticmethod
    def deserialize(
        mut d: Some[Deserializer],
    ) raises DeserializationError -> Self:
        comptime assert conforms_to(
            type_of(d), SelfDescribingDeserializer
        ), "Value requires a self-describing deserializer"
        # Sound because the only self-describing format in scope
        # (`EmberJsonDeserializer`) declares `comptime Value = Value`.
        return rebind_var[Self](d.deserialize_any())

    comptime ConversionToPythonErrorType = Error

    def to_python_object(self) raises -> PythonObject:
        match self:
            case .int(i):
                return PythonObject(i)
            case .uint(u):
                return PythonObject(u)
            case .float(f):
                return PythonObject(f)
            case .string(ref s):
                return PythonObject(s)
            case .bool(b):
                return PythonObject(b)
            case .object(ref obj):
                return obj.to_python_object()
            case .array(ref arr):
                return arr.to_python_object()
            case .null():
                return PythonObject()

    def get(ref self, path: PointerIndex) raises -> ref[self] Value:
        return resolve_pointer(self, path)

    def __getattr__(ref self, nameLit: StringLiteral) raises -> ref[self] Value:
        comptime name = type_of(nameLit)()
        comptime if name.startswith("/"):
            comptime index = PointerIndex.try_from_string(name)
            comptime assert Bool(index), "Failed to parse path: " + name
            return self.get(materialize[index.value()]())
        else:
            match self:
                case .object(ref obj):
                    return Pointer(to=obj[name]).unsafe_origin_cast[
                        origin_of(self)
                    ]()[]
                case _:
                    raise Error("Cannot use getattr on a non-object Value")

    def __setattr__(
        mut self, var nameLit: StringLiteral, var value: Value
    ) raises:
        comptime name = type_of(nameLit)()
        comptime if name.startswith("/"):
            comptime index = PointerIndex.try_from_string(name)
            comptime assert Bool(index), "Failed to parse path: " + name
            self.get(materialize[index.value()]()) = value^
        else:
            match self:
                case .object(ref obj):
                    obj[name] = value^
                case _:
                    raise Error("Cannot use setattr on a non-object Value")

    @always_inline
    def __setitem__(mut self, var key: String, var value: Value) raises:
        match self:
            case .object(ref obj):
                obj[key] = value^
            case _:
                raise Error("Value is not an object")

    @always_inline
    def __setitem__(mut self, idx: Int, var value: Value) raises:
        match self:
            case .array(ref arr):
                arr[idx] = value^
            case _:
                raise Error("Value is not an Array")
