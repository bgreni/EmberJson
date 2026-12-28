#!/usr/bin/env python3
"""Generates every harness (ember.mojo, blood/main.blood, glaze.cpp) from ONE
schema.

Every type is a plain derived/reflected struct in every language, so no
side gets a hand-written codec, with one exception: Blood's std.json has no
tuple codec, so `canada_tuple` needs a small manual `std.Json` impl there.

Each harness also prints a digest of every decoded field, which run.py
compares, so a workload only counts if all libraries produced the same data.
"""

import os

HERE = os.path.dirname(os.path.abspath(__file__))
I, F, S, B = "i64", "f64", "str", "bool"


def opt(t):
    return ("opt", t)


def vec(t):
    return ("vec", t)


def mp(t):
    return ("map", t)


def st(n):
    return ("st", n)


PT = ("pt",)

_user = dict(
    id=I, id_str=S, name=S, screen_name=S, location=S, description=S,
    url=opt(S), entities=st("UserEntities"), protected=B, followers_count=I,
    friends_count=I, listed_count=I, created_at=S, favourites_count=I,
    utc_offset=opt(I), time_zone=opt(S), geo_enabled=B, verified=B,
    statuses_count=I, lang=S, contributors_enabled=B, is_translator=B,
    is_translation_enabled=B, profile_background_color=S,
    profile_background_image_url=S, profile_background_image_url_https=S,
    profile_background_tile=B, profile_image_url=S, profile_image_url_https=S,
    profile_banner_url=opt(S), profile_link_color=S,
    profile_sidebar_border_color=S, profile_sidebar_fill_color=S,
    profile_text_color=S, profile_use_background_image=B, default_profile=B,
    default_profile_image=B, following=B, follow_request_sent=B,
    notifications=B,
)  # fmt: skip


def _status(retweet):
    d = dict(
        metadata=st("Metadata"), created_at=S, id=I, id_str=S, text=S,
        source=S, truncated=B, in_reply_to_status_id=opt(I),
        in_reply_to_status_id_str=opt(S), in_reply_to_user_id=opt(I),
        in_reply_to_user_id_str=opt(S), in_reply_to_screen_name=opt(S),
        user=st("TwUser"),
    )  # fmt: skip
    if retweet:
        d["retweeted_status"] = opt(st("Retweet"))
    d.update(
        retweet_count=I, favorite_count=I, entities=st("StatusEntities"),
        favorited=B, retweeted=B, possibly_sensitive=opt(B), lang=S,
    )  # fmt: skip
    return d


# Dependencies first.
STRUCTS = {
    # users_1k.json
    "Friend": dict(name=S, hobbies=vec(S)),
    "User": dict(id=I, name=S, city=S, age=I, friends=vec(st("Friend"))),
    # canada.json
    "Properties": dict(name=S),
    "Geometry": dict(type=S, coordinates=vec(vec(vec(F)))),
    "Feature": dict(
        type=S, properties=st("Properties"), geometry=st("Geometry")
    ),
    "Canada": dict(type=S, features=vec(st("Feature"))),
    "GeometryT": dict(type=S, coordinates=vec(vec(PT))),
    "FeatureT": dict(
        type=S, properties=st("Properties"), geometry=st("GeometryT")
    ),
    "CanadaT": dict(type=S, features=vec(st("FeatureT"))),
    # citm_catalog.json
    "Event": dict(
        description=opt(S), id=I, logo=opt(S), name=S, subTopicIds=vec(I),
        subjectCode=opt(I), subtitle=opt(S), topicIds=vec(I),
    ),  # fmt: skip
    "Price": dict(amount=I, audienceSubCategoryId=I, seatCategoryId=I),
    "Area": dict(areaId=I, blockIds=vec(I)),
    "SeatCategory": dict(areas=vec(st("Area")), seatCategoryId=I),
    "Performance": dict(
        eventId=I, id=I, logo=opt(S), name=opt(S), prices=vec(st("Price")),
        seatCategories=vec(st("SeatCategory")), seatMapImage=opt(S), start=I,
        venueCode=S,
    ),  # fmt: skip
    "Citm": dict(
        areaNames=mp(S), audienceSubCategoryNames=mp(S), blockNames=mp(S),
        events=mp(st("Event")), performances=vec(st("Performance")),
        seatCategoryNames=mp(S), subTopicNames=mp(S), subjectNames=mp(S),
        topicNames=mp(S), topicSubTopics=mp(vec(I)), venueNames=mp(S),
    ),  # fmt: skip
    # twitter.json
    "Url": dict(url=S, expanded_url=S, display_url=S, indices=vec(I)),
    "UrlList": dict(urls=vec(st("Url"))),
    "UserEntities": dict(
        url=opt(st("UrlList")), description=st("UrlList")
    ),
    "TwUser": _user,
    "Metadata": dict(result_type=S, iso_language_code=S),
    "Hashtag": dict(text=S, indices=vec(I)),
    "Mention": dict(screen_name=S, name=S, id=I, id_str=S, indices=vec(I)),
    "Size": dict(w=I, h=I, resize=S),
    "Sizes": dict(
        medium=st("Size"), small=st("Size"), thumb=st("Size"),
        large=st("Size"),
    ),  # fmt: skip
    "Media": dict(
        id=I, id_str=S, indices=vec(I), media_url=S, media_url_https=S, url=S,
        display_url=S, expanded_url=S, type=S, sizes=st("Sizes"),
        source_status_id=opt(I), source_status_id_str=opt(S),
    ),  # fmt: skip
    "StatusEntities": dict(
        hashtags=vec(st("Hashtag")), urls=vec(st("Url")),
        user_mentions=vec(st("Mention")), media=opt(vec(st("Media"))),
    ),  # fmt: skip
    "Retweet": _status(False),
    "Status": _status(True),
    "SearchMetadata": dict(
        completed_in=F, max_id=I, max_id_str=S, next_results=S, query=S,
        refresh_url=S, count=I, since_id=I, since_id_str=S,
    ),  # fmt: skip
    "Twitter": dict(
        statuses=vec(st("Status")), search_metadata=st("SearchMetadata")
    ),
    # twitter.json, a few fields wanted and the rest skipped
    "MiniUser": dict(screen_name=S, followers_count=I),
    "MiniStatus": dict(id=I, text=S, retweet_count=I, user=st("MiniUser")),
    "MiniTwitter": dict(statuses=vec(st("MiniStatus"))),
}

# workload -> root type
WORKLOADS = {
    "twitter": st("Twitter"),
    "twitter_partial": st("MiniTwitter"),
    "citm": st("Citm"),
    "canada": st("Canada"),
    "canada_tuple": st("CanadaT"),
    "users": vec(st("User")),
    "status": st("Status"),
    "user": st("User"),
}


def mangle(t):
    if isinstance(t, str):
        return t
    if t[0] == "st":
        return t[1]
    return "_".join([t[0]] + [mangle(x) for x in t[1:]])


def all_types():
    seen = {}

    def add(t):
        if t in seen:
            return
        if t[0] in ("opt", "vec", "map"):
            add(t[1])
        if t[0] == "st":
            for f in STRUCTS[t[1]].values():
                add(f)
        seen[t] = 1

    for t in WORKLOADS.values():
        add(t)
    return list(seen)


# ---------------------------------------------------------------- Mojo
def mj(t):
    prim = {I: "Int64", F: "Float64", S: "String", B: "Bool"}
    if isinstance(t, str):
        return prim[t]
    return {
        "opt": lambda: f"Optional[{mj(t[1])}]",
        "vec": lambda: f"List[{mj(t[1])}]",
        "map": lambda: f"Dict[String, {mj(t[1])}]",
        "st": lambda: t[1],
        "pt": lambda: "Tuple[Float64, Float64]",
    }[t[0]]()


def mj_init(t):
    if isinstance(t, str):
        return {I: "0", F: "0", S: '""', B: "False"}[t]
    return "None" if t[0] == "opt" else mj(t) + "()"


def gen_mojo():
    o = [
        '"""GENERATED by gen.py. Do not edit."""',
        "from emberjson import from_json",
        "from std.memory import bitcast",
        "from std.sys import argv",
        "from std.time import perf_counter_ns",
        "",
    ]
    for n, fs in STRUCTS.items():
        o.append(f"\nstruct {n}(Copyable, Defaultable):")
        o += [f"    var {f}: {mj(t)}" for f, t in fs.items()]
        o.append("\n    def __init__(out self):")
        o += [f"        self.{f} = {mj_init(t)}" for f, t in fs.items()]
        o.append("")
    o.append(
        """
@always_inline
def mix(mut h: UInt64, x: UInt64):
    h = (h ^ x) * 0x100000001B3
    h ^= h >> 29
"""
    )
    for t in all_types():
        o.append(f"\ndef d_{mangle(t)}(mut h: UInt64, x: {mj(t)}):")
        if t == I:
            o.append("    mix(h, UInt64(x))")
        elif t == F:
            o.append("    mix(h, bitcast[DType.uint64](x))")
        elif t == B:
            o.append("    mix(h, UInt64(1) if x else UInt64(0))")
        elif t == S:
            o.append("    mix(h, UInt64(x.byte_length()))")
            o.append("    for b in x.as_bytes():\n        mix(h, UInt64(b))")
        elif t[0] == "pt":
            o.append("    d_f64(h, x[0])\n    d_f64(h, x[1])")
        elif t[0] == "opt":
            o.append(
                "    if x:\n        mix(h, 1)\n"
                f"        d_{mangle(t[1])}(h, x.value())\n"
                "    else:\n        mix(h, 0)"
            )
        elif t[0] == "vec":
            o.append("    mix(h, UInt64(len(x)))")
            o.append(f"    for e in x:\n        d_{mangle(t[1])}(h, e)")
        elif t[0] == "map":
            o.append("    mix(h, UInt64(len(x)))")
            o.append(
                "    var sum: UInt64 = 0\n    for e in x.items():\n"
                "        var k: UInt64 = 7\n        d_str(k, e.key)\n"
                f"        d_{mangle(t[1])}(k, e.value)\n"
                "        sum += k\n    mix(h, sum)"
            )
        else:
            o += [
                f"    d_{mangle(f)}(h, x.{n})"
                for n, f in STRUCTS[t[1]].items()
            ]
        o.append("")
    o.append(
        """
def run[
    T: Movable & Deinitable, dig: def(mut UInt64, T) thin -> None
](docs: List[String], trials: Int) raises:
    var h: UInt64 = 0xCBF29CE484222325
    for doc in docs:
        var v = from_json[T](doc)
        dig(h, v)
    print("digest", h)
    if len(docs) == 1:
        # One document: the parse, and the parse plus freeing the result.
        for _ in range(trials):
            var t0 = perf_counter_ns()
            var v = from_json[T](docs[0])
            var t1 = perf_counter_ns()
            _ = v^
            var t2 = perf_counter_ns()
            print(t1 - t0, t2 - t0)
    else:
        # A batch of small documents, each freed before the next.
        for _ in range(trials):
            var t0 = perf_counter_ns()
            for doc in docs:
                var v = from_json[T](doc)
                _ = v^
            var t2 = perf_counter_ns()
            print(t2 - t0, t2 - t0)


def main() raises:
    # ember WORKLOAD FILE doc|lines TRIALS
    var a = argv()
    var text: String
    with open(String(a[2]), "r") as f:
        text = f.read()
    var docs = List[String]()
    if String(a[3]) == "lines":
        for line in text.split("\\n"):
            if line.byte_length() > 0:
                docs.append(String(line))
    else:
        docs.append(text)
    var trials = Int(String(a[4]))
    var w = String(a[1])"""
    )
    kw = "if"
    for w, t in WORKLOADS.items():
        o.append(f'    {kw} w == "{w}":')
        o.append(f"        run[{mj(t)}, d_{mangle(t)}](docs, trials)")
        kw = "elif"
    o.append('    else:\n        raise Error("unknown workload")')
    return "\n".join(o) + "\n"


# --------------------------------------------------------------- Blood
def bl(t):
    if isinstance(t, str):
        return t
    return {
        "opt": lambda: f"Option<{bl(t[1])}>",
        "vec": lambda: f"Vec<{bl(t[1])}>",
        "map": lambda: f"Map<str, {bl(t[1])}>",
        "st": lambda: t[1],
        "pt": lambda: "Point",
    }[t[0]]()


POINT = """
/// std.json has no tuple codec; this is jsonbench's `Point`, with f64.
@derive(Copy)
pub struct Point { a: f64, b: f64 }

@inline
priv fn expect_byte(bytes: [u8], mut at: u64, c: u8, what: str) fails { std.json.Bad } {
    let p: u64 = std.json.skip_ws(bytes, at)
    if p >= bytes.len || bytes[p] != c {
        fail std.json.Bad { at: p, field: .None, expected: what.clone(), found: .Other }
    }
    at = p + 1
}

impl std.Json for Point {
    fn to_json(x: Self, mut out: [u8], mut at: u64) {
        std.json.put(mut out, mut at, "[")
        std.Json.to_json(x.a, mut out, mut at)
        std.json.put(mut out, mut at, ",")
        std.Json.to_json(x.b, mut out, mut at)
        std.json.put(mut out, mut at, "]")
    }
    fn from_json(bytes: [u8], mut at: u64) -> Point fails { std.json.Bad } {
        expect_byte(bytes, mut at, '[', "[")?
        let a: f64 = std.Json.from_json(bytes, mut at)?
        expect_byte(bytes, mut at, ',', ",")?
        let b: f64 = std.Json.from_json(bytes, mut at)?
        expect_byte(bytes, mut at, ']', "]")?
        Point { a, b }
    }
    fn from_json_at(bytes: [u8], mut at: u64, _depth: u64) -> Point fails { std.json.Bad } { std.Json.from_json(bytes, mut at)? }
    fn absent() -> Point fails { std.json.Bad } {
        fail std.json.Bad { at: 0, field: .None, expected: "point", found: .Missing }
    }
}
"""

BLOOD_RUN = """
/// Takes and frees `v`. An unused `let _v` is freed at a point the source does
/// not show, so the timed code moves the value here instead.
@inline(never)
priv fn free<T>(move v: T) { let _w: T = v }
priv fn run<T: std.Json>(docs: Vec<Vec<u8>>, trials: u64, dig: (mut u64, T) -> ()) needs { std.sys.Stdio } fails { std.json.Bad } {
    let h: u64 = 0xCBF29CE484222325
    for doc in docs {
        let v: T = std.json.decode_bytes<T>(doc)?
        dig(mut h, v)
    }
    std.sys.Stdio.write_out("digest $h\\n") ?? ()
    for _ in 0..trials {
        let t0: u64 = std.perf.now_ns()
        let t1: u64 = t0
        if docs.len() == 1 {
            // One document: the parse, and the parse plus freeing the result.
            let v: T = std.json.decode_bytes<T>(docs[0])?
            t1 = std.perf.now_ns()
            free(move v)
        } else {
            // A batch of small documents, each freed before the next.
            for doc in docs { free(std.json.decode_bytes<T>(doc)?) }
        }
        let t2: u64 = std.perf.now_ns()
        let parse: u64 = if docs.len() == 1 { t1 - t0 } else { t2 - t0 }
        std.sys.Stdio.write_out("$parse ${t2 - t0}\\n") ?? ()
    }
}

priv fn split(text: Vec<u8>, lines: bool) -> Vec<Vec<u8>> {
    let docs: Vec<Vec<u8>> = Vec.new()
    if !lines {
        docs.push(text.clone())
        return docs
    }
    let cur: Vec<u8> = Vec.new()
    for b in text {
        if b == '\\n' {
            if cur.len() > 0 { docs.push(cur.clone()) }
            cur.clear()
        } else {
            cur.push(b)
        }
    }
    if cur.len() > 0 { docs.push(cur) }
    docs
}

// blood WORKLOAD FILE doc|lines TRIALS
pub fn main() -> u8 {
    provide { std.sys.SystemFs, std.sys.SystemEnv, std.sys.SystemStdio } {
        let args: Vec<str> = std.os.args()
        let text: Vec<u8> = std.sys.Fs.read(args[1]) ?? []
        let docs: Vec<Vec<u8>> = split(text, args[2] == "lines")
        let trials: u64 = std.num.parse_u64(args[3]) ?? 1
        let w: str = args[0].clone()
        try {
            %s
            0
        } catch { e => { std.sys.Stdio.eprintln(e.format()); 1 } }
    }
}
"""


def gen_blood():
    o = ["/// GENERATED by gen.py. Do not edit.", "namespace vsbench;", POINT]
    for n, fs in STRUCTS.items():
        o.append("@derive(std.Json)")
        o.append(f"pub struct {n} {{")
        o += [f"    {f}: {bl(t)}," for f, t in fs.items()]
        o.append("}\n")
    o.append(
        "@inline @overflow(wrap)\npriv fn mix(mut h: u64, x: u64) {\n"
        "    h = (h ^ x) * 0x100000001B3\n    h = h ^ (h >> 29)\n}\n"
    )
    for t in all_types():
        o.append(f"priv fn d_{mangle(t)}(mut h: u64, x: {bl(t)}) {{")
        if t == I:
            o.append("    mix(mut h, x.to_u64())")
        elif t == F:
            o.append("    mix(mut h, x.to_bits())")
        elif t == B:
            o.append("    mix(mut h, if x { 1 } else { 0 })")
        elif t == S:
            o.append("    let b: [u8] = x\n    mix(mut h, b.len)")
            o.append("    for i in 0..b.len { mix(mut h, b[i].to_u64()) }")
        elif t[0] == "pt":
            o.append("    d_f64(mut h, x.a)\n    d_f64(mut h, x.b)")
        elif t[0] == "opt":
            o.append(
                "    match x {\n"
                f"        .Some(v) => {{ mix(mut h, 1); d_{mangle(t[1])}(mut h, v) }},\n"
                "        .None => mix(mut h, 0),\n    }"
            )
        elif t[0] == "vec":
            o.append("    mix(mut h, x.len())")
            o.append(f"    for e in x {{ d_{mangle(t[1])}(mut h, e) }}")
        elif t[0] == "map":
            o.append(
                "    let ks: [str] = x.keys_view()\n"
                f"    let vs: [{bl(t[1])}] = x.values_view()\n"
                "    mix(mut h, ks.len)\n"
                "    let sum: u64 = 0\n"
                "    for i in 0..ks.len { let k: u64 = 7; d_str(mut k, ks[i]); "
                f"d_{mangle(t[1])}(mut k, vs[i]); sum = sum.wrapping_add(k) }}\n"
                "    mix(mut h, sum)"
            )
        else:
            o += [
                f"    d_{mangle(f)}(mut h, x.{n})"
                for n, f in STRUCTS[t[1]].items()
            ]
        o.append("}\n")
    arms = " else ".join(
        f'if w == "{w}" {{ run<{bl(t)}>(docs, trials, '
        f"{{ (mut h: u64, v: {bl(t)}) -> () => d_{mangle(t)}(mut h, v) }})? }}"
        for w, t in WORKLOADS.items()
    )
    o.append(BLOOD_RUN % arms)
    return "\n".join(o)


# ----------------------------------------------------------- C++ (Glaze)
CPP_HEAD = """// GENERATED by gen.py. Do not edit.
#include <array>
#include <bit>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#ifdef MIMALLOC
#include <mimalloc-new-delete.h>
#endif
#include "glaze/json.hpp"

using u64 = std::uint64_t;
using Point = std::array<double, 2>;
"""

CPP_RUN = """
// Unknown keys must be allowed: the partial schemas rely on it.
#ifdef STRICT
// Matches what std.json and from_json always check.
struct Opts : glz::opts {
    bool validate_skipped = true;
    bool validate_trailing_whitespace = true;
    bool error_on_missing_array_elements = true;
};
constexpr Opts OPTS{{glz::opts{.error_on_unknown_keys = false, .error_on_missing_keys = true}}};
#else
constexpr auto OPTS = glz::opts{.error_on_unknown_keys = false};
#endif

template <class T>
[[gnu::noinline]] void decode(T& v, const std::string& doc) {
    if (auto ec = glz::read<OPTS>(v, doc)) {
        std::fprintf(stderr, "%s\\n", glz::format_error(ec, doc).c_str());
        std::exit(1);
    }
}

static u64 now() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

template <class T, class Dig>
void run(const std::vector<std::string>& docs, int trials, Dig dig) {
    u64 h = 0xCBF29CE484222325;
    for (auto& doc : docs) {
        T v{};
        decode(v, doc);
        dig(h, v);
    }
    std::printf("digest %llu\\n", (unsigned long long)h);
#ifdef REUSE
    // Glaze can read into an existing object and keep its allocations, so
    // nothing is freed. Not like for like: std.json and from_json cannot.
    T v{};
    for (int i = 0; i < trials; ++i) {
        u64 t0 = now();
        for (auto& doc : docs) decode(v, doc);
        u64 dt = now() - t0;
        std::printf("%llu %llu\\n", (unsigned long long)dt, (unsigned long long)dt);
    }
    return;
#endif
    for (int i = 0; i < trials; ++i) {
        u64 t0 = now(), t1 = 0;
        if (docs.size() == 1) {
            // One document: the parse, and the parse plus freeing the result.
            T v{};
            decode(v, docs[0]);
            t1 = now();
        } else {
            // A batch of small documents, each freed before the next.
            for (auto& doc : docs) {
                T v{};
                decode(v, doc);
            }
        }
        u64 t2 = now();
        if (!t1) t1 = t2;
        std::printf("%llu %llu\\n", (unsigned long long)(t1 - t0), (unsigned long long)(t2 - t0));
    }
}

// glaze WORKLOAD FILE doc|lines TRIALS
int main(int, char** a) {
    std::ifstream f(a[2], std::ios::binary);
    std::string text{std::istreambuf_iterator<char>(f), {}};
    std::vector<std::string> docs;
    if (std::string_view(a[3]) == "lines") {
        for (size_t p = 0; p < text.size();) {
            size_t e = text.find('\\n', p);
            if (e == std::string::npos) e = text.size();
            if (e > p) docs.push_back(text.substr(p, e - p));
            p = e + 1;
        }
    } else {
        docs.push_back(text);
    }
    int trials = std::atoi(a[4]);
    std::string_view w = a[1];
"""


def cx(t):
    if isinstance(t, str):
        return {I: "std::int64_t", F: "double", S: "std::string", B: "bool"}[t]
    return {
        "opt": lambda: f"std::optional<{cx(t[1])}>",
        "vec": lambda: f"std::vector<{cx(t[1])}>",
        "map": lambda: f"std::unordered_map<std::string, {cx(t[1])}>",
        "st": lambda: t[1],
        "pt": lambda: "Point",
    }[t[0]]()


def cx_name(f):
    return "protected_" if f == "protected" else f  # a C++ keyword


def gen_cpp():
    o = [CPP_HEAD]
    for n, fs in STRUCTS.items():
        o.append(f"struct {n} {{")
        o += [f"    {cx(t)} {cx_name(f)}{{}};" for f, t in fs.items()]
        o.append("};\n")
    o.append(
        "template <>\nstruct glz::meta<TwUser> {\n"
        "    static constexpr std::string_view rename_key(const std::string_view k) {\n"
        '        return k == "protected_" ? std::string_view("protected") : k;\n'
        "    }\n};\n"
    )
    o.append(
        "static inline void mix(u64& h, u64 x) {\n"
        "    h = (h ^ x) * 0x100000001B3;\n    h ^= h >> 29;\n}\n"
    )
    for t in all_types():
        o.append(f"static void d_{mangle(t)}(u64& h, const {cx(t)}& x) {{")
        if t == I:
            o.append("    mix(h, (u64)x);")
        elif t == F:
            o.append("    mix(h, std::bit_cast<u64>(x));")
        elif t == B:
            o.append("    mix(h, x ? 1 : 0);")
        elif t == S:
            o.append("    mix(h, x.size());")
            o.append("    for (unsigned char c : x) mix(h, c);")
        elif t[0] == "pt":
            o.append("    d_f64(h, x[0]);\n    d_f64(h, x[1]);")
        elif t[0] == "opt":
            o.append(f"    mix(h, x ? 1 : 0);\n    if (x) d_{mangle(t[1])}(h, *x);")
        elif t[0] == "vec":
            o.append("    mix(h, x.size());")
            o.append(f"    for (auto& e : x) d_{mangle(t[1])}(h, e);")
        elif t[0] == "map":
            o.append(
                "    mix(h, x.size());\n    u64 sum = 0;\n"
                "    for (auto& [key, val] : x) {\n        u64 k = 7;\n"
                f"        d_str(k, key);\n        d_{mangle(t[1])}(k, val);\n"
                "        sum += k;\n    }\n    mix(h, sum);"
            )
        else:
            o += [
                f"    d_{mangle(f)}(h, x.{cx_name(n)});"
                for n, f in STRUCTS[t[1]].items()
            ]
        o.append("}\n")
    o.append(CPP_RUN.rstrip("\n"))
    for w, t in WORKLOADS.items():
        o.append(f'    if (w == "{w}") run<{cx(t)}>(docs, trials, d_{mangle(t)});')
    o.append("}")
    return "\n".join(o) + "\n"


def main():
    os.makedirs(f"{HERE}/blood", exist_ok=True)
    open(f"{HERE}/ember.mojo", "w").write(gen_mojo())
    open(f"{HERE}/blood/main.blood", "w").write(gen_blood())
    open(f"{HERE}/glaze.cpp", "w").write(gen_cpp())
    open(f"{HERE}/blood/package.blood", "w").write(
        'Package {\n    name: "vsbench"\n    src: "."\n'
        '    entry: "vsbench.main"\n    caps: [.Fs, .Env, .Stdio]\n}\n'
    )


if __name__ == "__main__":
    main()
