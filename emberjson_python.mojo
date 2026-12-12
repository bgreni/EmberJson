from emberjson import Value, minify as minify_mojo, from_json
from std.python import PythonObject, Python
from std.python.bindings import PythonModuleBuilder
import std.math as math
from std.os import abort


def _try_to_int(key: PythonObject) -> Optional[Int]:
    try:
        return Int(py=key)
    except e:
        return None


def _try_to_str(key: PythonObject) -> Optional[String]:
    try:
        return String(key)
    except e:
        return None


__extension Value:
    @staticmethod
    def _get_self(
        py_self: PythonObject,
    ) -> Pointer[Self, MutAnyOrigin]:
        try:
            return py_self.downcast_value_ptr[Self]()
        except e:
            abort(
                String(
                    (
                        "Python method receiver object did not have the"
                        " expected type:"
                    ),
                    e,
                )
            )

    @staticmethod
    def _py_get(
        py_self: PythonObject, key: PythonObject
    ) raises -> PythonObject:
        ref self = Self._get_self(py_self)[]

        var ind = _try_to_int(key)
        if ind:
            return PythonObject(alloc=self[ind[]].copy())
        var k = _try_to_str(key)
        if k:
            var s = k[]
            if not s.startswith("/"):
                s = String("/", s)
            return PythonObject(alloc=self.get(s).copy())

        raise Error("key is not an integer or string: ", key)

    @staticmethod
    def _to_py(py_self: PythonObject) raises -> PythonObject:
        ref self = Self._get_self(py_self)[]
        return self.to_python_object()


@export
def PyInit_emberjson_python() -> PythonObject:
    try:
        var m = PythonModuleBuilder("emberjson_python")
        m.def_function[parse]("parse")
        m.def_function[minify]("minify")
        _ = (
            m.add_type[Value]("Value")
            .def_method[Value._py_get]("get")
            .def_method[Value._to_py]("to_py")
        )
        return m.finalize()
    except e:
        abort(String("error creating Python Mojo module:", e))


def parse(obj: PythonObject) raises -> PythonObject:
    return PythonObject(alloc=from_json[Value](String(obj)))


def minify(obj: PythonObject) raises -> PythonObject:
    return PythonObject(minify_mojo(String(obj)))
