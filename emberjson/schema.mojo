# EmberJson's JSON coercions for emberserde's `Transform`. Field validation,
# clamping and redaction are emberserde annotations
# (`@__annotation(Range(0, 10))`, `Transform(clamp[0, 100])`,
# `SerializeWith(f)`); these stay here because they read EmberJson's `Value`.
from emberjson import Value, from_json


##########################################################
# Coerce
##########################################################

# JSON coercions for emberserde's `Transform`:
# `@__annotation(Transform(coerce_int)) var n: Int64` binds `5`, `5.0` and
# `"5"` alike. Each takes the parsed `Value`, so a custom
# `def(Value) raises -> T` works the same way.


def coerce_int(v: Value) raises -> Int64:
    """Coerces an integer, float or numeric string to `Int64`."""
    match v:
        case .int(i):
            return i
        case .uint(u):
            if u <= UInt64(Int64.max):
                return Int64(u)
        case .float(f):
            # 2^63 is exact in `Float64`; NaN fails both comparisons.
            if f >= -9223372036854775808.0 and f < 9223372036854775808.0:
                return Int64(f)
        case .string(ref s):
            return from_json[Int64](s)
        case _:
            pass
    raise Error("Value cannot be converted to an integer")


def coerce_uint(v: Value) raises -> UInt64:
    """Coerces a non-negative number or numeric string to `UInt64`."""
    match v:
        case .uint(u):
            return u
        case .int(i):
            if i >= 0:
                return UInt64(i)
        case .float(f):
            # 2^64 is exact in `Float64`; NaN fails both comparisons.
            if f >= 0.0 and f < 18446744073709551616.0:
                return UInt64(f)
        case .string(ref s):
            return from_json[UInt64](s)
        case _:
            pass
    raise Error("Value cannot be converted to an unsigned integer")


def coerce_float(v: Value) raises -> Float64:
    """Coerces an integer, float or numeric string to `Float64`."""
    match v:
        case .int(i):
            return Float64(i)
        case .uint(u):
            return Float64(u)
        case .float(f):
            return f
        case .string(ref s):
            return from_json[Float64](s)
        case _:
            raise Error("Value cannot be converted to a float")


def coerce_string(v: Value) raises -> String:
    """Coerces a string, number, bool or null to its `String` text."""
    match v:
        case .string(ref s):
            return s
        case .int(i):
            return String(i)
        case .uint(u):
            return String(u)
        case .float(f):
            return String(f)
        case .bool(b):
            return String(b)
        case .null():
            return "null"
        case _:
            raise Error("Value cannot be converted to a string")
