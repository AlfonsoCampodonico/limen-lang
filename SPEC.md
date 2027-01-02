# Limen language specification

This document describes Limen as implemented by this repository's compiler: native code (`limen build`, and `limen run` and `limen test`, which build a development program and run it), and `limen eval`, which interprets a program's IR where the program needs a C compiler and there is none (section 17). It is meant to be read whole, by people and by models writing Limen. Where the two backends differ, the difference is stated.

## 1. The idea

Limen code can only touch the outside world through **capabilities**: values that grant authority. There is no global `print`, `open`, `http.get` or clock. The program starts with one capability, `root: Root`, and passes narrower ones to the functions that need them. A function's parameter types therefore say everything it can do.

```
fn main(root: Root) -> Result[(), IoError] {
    let gh = root.net.only("api.example.com")   // narrower capability
    let names = fetch_repos(gh, "rust-lang")?
    root.stdout.print("{names.len()} repos")
    Ok(())
}

fn fetch_repos(net: Net, org: Str) -> Result[List[Str], IoError] {
    let resp = net.get("http://api.example.com/orgs/{org}/repos")?
    Ok(parse_names(resp.body))
}

fn parse_names(body: Str) -> List[Str] {   // no capabilities: cannot do I/O
    body.split("\"full_name\":").skip(1).map(|c| c.trim().split("\"").get(1) ?? "?")
}
```

## 2. Lexical structure

- **Comments:** `//` to the end of the line. There are no block comments.
- **Doc comments:** the `//` lines directly above an item, a struct field, an enum variant or an interface method, with no blank line in between, document it. The comment block at the very top of a file, followed by a blank line or by the file's first `use`, documents the module. In a comment, lines indented by two or more spaces under a blank line or a line that ends in `:` are code, as fenced ones are. `limen doc` reads them; there is no special marker.
- **Identifiers:** `[A-Za-z_][A-Za-z0-9_]*`. By convention types and enum variants start with an uppercase letter, everything else lowercase. Patterns rely on this (section 7).
- **Keywords:** `fn let mut if else match for in while return struct enum true false group break continue pub use interface dyn select defer errdefer yield`. `type`, `bits`, `device`, `chip`, `test`, `bench`, `fuzz`, `foreign`, `until`, `interleaved`, `unit` and `with` are words only where they start their construct, `at` only after a field of a `bits` type, a device or a chip, and `read`, `write` and `step` only in a device's fields, so they stay usable as names: a field can be called `type`.
- **Integers:** decimal digits, `_` allowed as a separator (`1_000_000`); hex after `0x` (`0xff`, `0xFF_00`) and binary after `0b` (`0b1010`), with `_` too. A literal must fit in an `Int`: up to `9223372036854775807`, or `0x7fff_ffff_ffff_ffff` (E0005). A hex or binary literal with no digits, or a digit its base does not have (`0b102`), is E0005 too.
- **Floats:** digits with a fraction (`1.5`), an exponent (`1e9`, `2.5E-3`), or both. `_` is allowed. There is no leading-dot form (`.5`).
- **Numbers with a unit:** a decimal integer or a float with a unit's name right after it, no space between: `5ms`, `1.5s`, `100MiB` (section 4, "Units of measure"). A hex or binary literal takes none.
- **Strings:** `"..."`, may span lines. Escapes: `\n \t \r \\ \" \{ \} \0`, and `\u{...}` with 1 to 6 hex digits for a Unicode character, written as its UTF-8 bytes (`"caf\u{e9}"` is `"café"`). A code point past `10ffff`, or from `d800` to `dfff` (reserved for UTF-16), is not a character. Any other escape is error E0006.
- **Interpolation:** `{expr}` inside a string evaluates any expression, including ones with their own strings: `"{xs.join(", ")}"`. An empty `{}` is error E0007; write `\{` for a literal brace.
- **Format specs:** `{expr:spec}` lays the value out: `"{total:.2}"`, `"{n:>8}"`, `"{id:08x}"`. The first `:` outside brackets and strings ends the expression, and the rest, up to the `}`, is the spec. A spec is `[[fill]align][+][0][width][,|_][.precision][kind]`, all of it text but a width or a precision in braces:
  - `<`, `>` or `^` puts the text on the left, the right or in the middle of `width` code points (the odd one on the right), padded with `fill`, any one character, a space when none is given: `{name:<12}`, `{t:*^9}`. Without an align, numbers go on the right and everything else on the left. A text longer than the width is kept whole.
  - `+` writes a sign on a number that is not negative; `0` pads a number with zeros after its sign (`{-42:05}` is `-0042`), and takes no align.
  - `,` or `_` puts that separator between groups of three digits of the whole part (`{1234567.891:,.2}` is `1,234,567.89`); in base 2, 8 or 16 only `_` is allowed, and it groups by four (`{0xdeadbeef:_x}` is `dead_beef`).
  - `.precision`, 0 to 30, writes a `Float` or `Float32` with exactly that many decimals, rounded as `to_fixed` rounds.
  - The kind `x`, `X`, `o` or `b` writes an integer in base 16 (lowercase, uppercase), 8 or 2; a negative signed one with a `-` (`{-255:x}` is `-ff`), and a `UInt` as its bits (`{(-1).to_uint64():x}` is `ffffffffffffffff`). `%` writes a `Float` or `Float32` times 100 with a `%` sign, with the precision's decimals or none: `{0.4567:.1%}` is `45.7%`.
  - The kind `e` or `E` writes a `Float` or `Float32` with one digit before the point and an exponent of at least two digits, `.precision` digits after the point, rounded the same way: `{12345.678:.3e}` is `1.235e+04`, and with `E`, `1.235E+04`. Without a precision it keeps the digits the value prints with (15 significant ones, 6 for a `Float32`), less the zeros at the end: `{1500.0:e}` is `1.5e+03`. It takes no `,` or `_`.
  - A width or a precision can be code in braces, any `Int` expression: `{name:<{w}}`, `{title:^{cols - 4}}`, `{x:{w}.{places}}`. The value is computed first, then the width, then the precision. A width below zero is no width, and a precision goes to the nearest of 0 to 30, as `to_fixed`'s does; neither panics. Empty braces are E0150, and code that is not an `Int` is E0201.

  Width, fill and align work on any value that interpolates, on the text section 13 gives it; the rest need a number of the kind they name. A spec that does not parse, or asks a value for what it does not have (`{n:.2}` on an `Int`, `{s:x}` on a `Str`), is error E0150, found at compile time.
- **Tagged strings:** a name right before a string, with no space between, tags it: `sql"SELECT * FROM users WHERE id = {id}"`, `html"<p>{name}</p>"`. The string is not built into a `Str`: its literal text and its values go, apart, to the tag, which decides what each value becomes, so a value can never turn into SQL or markup. The tag is a function `fn tag(t: Template[V]) -> R` (a function named `tag` in the module the name is, or a function of that name in scope), and `t` holds `parts`, the text around the values (one more than the values), and `values`, each `{expr}` as a `V`. A value of a type that is not `V` is lifted into one: a `Str` when `V` is `Str`; else, when `V` is an enum, wrapped in its one variant that holds just that type (`{id}` is `sql.Arg.Integer(id)`), and an `Option` of such a type is wrapped when it is `Some`, and is `V`'s one variant without a payload when it is `None`. A value of a refined type (section 4) that has no variant of its own goes in as its base does, alone or in an `Option`. Anything else, or a type that two variants hold, is E0151, found at compile time. A value with a format spec is its formatted `Str`: `html"<td>{price:.2}</td>"`. `V` must be known from the tag's parameter (`Template[sql.Arg]`), not left generic.
- **Raw strings:** a string between backticks is its bytes as they are, with no escapes and no interpolation: `` `{"type": "ERROR"}` `` is `"\{\"type\": \"ERROR\"\}"`. It may span lines, and goes wherever a string literal does, patterns included. A backtick cannot be in one; write `"..."` for that. An unclosed one is E0002.
- **Multi-line strings:** `"""` at the end of a line opens one, its text is on the lines that follow, and `"""` on a line of its own closes it; code may follow the closing `"""` on that line. The closing line's indentation (its spaces and tabs, byte for byte) is taken off every line, and the line breaks right after the opening `"""` and right before the closing one are not part of the string:
  ```
  c.write("""
      HTTP/1.1 200 OK
      Content-Type: {kind}

      {body}
      """)
  ```
  is `"HTTP/1.1 200 OK\nContent-Type: {kind}\n\n{body}"`. Escapes and interpolation work as in `"..."`, and `"` needs no escape (write `\"""` for a line that starts with three quotes). A line ending in `\` goes on with the next line, with no line break, and the next line's indentation is still taken off. A line indented less than the closing `"""` is error E0009, unless it holds only spaces and tabs (it is then an empty line); so is text after the opening `"""`, and a `\` ending the last line. A line break written `\r\n` in the file is `\n` in the string. For a protocol that wants `\r\n` line ends, replace them: `"""...""".replace("\n", "\r\n")`. An interpolation's code is code, not text: it may span lines, and those lines keep their indentation.
- **Symbols:** `( ) { } [ ] , : ; . | + - * / % ! ? = < > & ^ ~ -> => == != <= >= && || << >> ..< |> ?.`. `?.` is one symbol (safe navigation), so `e?.name` is never `?` followed by `.name`; write `(e?).name` for that.

### Newlines

Statements are separated by a newline or `;`. Two statements on one line without `;` is error E0004. An expression continues onto the next line only in these cases:

- A line starting with `.` (or `?.`) continues a method chain:
  ```
  let n = xs
      .map(|x| x * 2)
      .sum()
  ```
- A line starting with `|>` continues a pipeline (section 5):
  ```
  let line = name
      |> text.pad_right(12, ".")
      |> with_price(price)
  ```
- Any other binary operator continues the expression only at the **end** of a line; one at the start of a line does not. So `a\n-1` is two statements.
- `(`, `[` and `?` at the start of a line do not apply to the previous line: `f\n(x)` is two statements.
- Inside `(...)`, `[...]`, struct literals, parameter lists and match arms, a newline can replace a `,`.

## 3. Types

| Type | Values | Notes |
| --- | --- | --- |
| `Int` | 64-bit signed integers | A `+`, `-` or `*` whose result does not fit panics (`integer overflow`), in every build; so do `-x`, `x / -1` and `abs()` of the smallest Int. `+%`, `-%` and `*%` wrap instead (section 5). `x % -1` is 0, and `Float.to_int()` saturates (NaN gives 0). `Int64` is another name for `Int`, the same type, so it reads naturally beside `UInt64` and in foreign blocks. For integers that grow instead, `bigint.BigInt`, and for exact decimal fractions, `decimal.Decimal` (section 19). |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | unsigned integers of 8, 16, 32 and 64 bits | Arithmetic past the range panics, as for `Int`: `0 - 1` too. `+%`, `-%` and `*%` wrap modulo 2^bits. A shift by the width or more gives 0. An integer literal takes the type where one is expected (`let b: UInt8 = 255`, `[1, 2]` as a `List[UInt16]`, a match arm) and must fit (E0201); there is no unary minus. A UInt does not mix with `Int` or with another fixed-size type (E0201, with a note naming the conversion): convert with `n.to_uint8()` and the like, which wrap, and `u.to_int()`. For bytes, hashes and C's formats. |
| `Int8`, `Int16`, `Int32` | signed integers of 8, 16 and 32 bits, two's complement | Every rule of the `UInt` types, with signed wrapping: `Int8` 127 +% 1 is -128. `>>` shifts in the sign, so a shift by the width or more gives 0, or -1 for a negative value; a negative shift count and division by zero panic, as for `Int`. A literal may be negative (`let t: Int16 = -40`) and must fit: `let b: Int8 = 128` is E0201, which names the range (-128 to 127). `-x`, `x / -1` and `abs()` of the smallest value panic, as for `Int`. For samples, file formats' signed fields, protobuf's int32 and C's `int8_t` to `int32_t`. |
| `Float` | IEEE 754 double | No fused multiply-add, so both backends give identical results. |
| `Float32` | IEEE 754 single | Each result is rounded once to single precision, never computed wider, so both backends agree. A float literal takes the type where one is expected (`let x: Float32 = 0.1`, `[1.5, 2.0]` as a `List[Float32]`, `x * 2.0`): it is read as a `Float` and rounded to the nearest `Float32`. It does not mix with `Float` (E0201, with a note naming the conversion): `x.to_float()` is exact, `f.to_float32()` rounds to the nearest (past the largest, an infinity), and every integer type has `to_float32()`. It prints with 6 significant digits (`0.1`, `0.333333`, `1.67772e+07`), and one decimal for a whole number under 10^7 (`3.0`). For SIMD lanes (`Simd[Float32, 8]`), graphics and machine-learning data, and C's `float`. |
| `Bool` | `true`, `false` | |
| `Str` | immutable byte strings | `len()` counts bytes, and `slice` cuts at bytes. The bytes are UTF-8 when they came from a literal, but nothing checks it: `slice` can cut a character in two, and a file or a request may hold anything. `to_upper` and `to_lower` change ASCII letters only; the `unicode` and `text` modules (section 19) work on characters. |
| `Bytes` | binary data | Built with `bytes([104, 105])`, `bytes_of(0, n)` or `s.to_bytes()`; prints as `bytes([104, 105])`. A value like `List`: `b[i] = x`, `push` and the other changes (section 11) change a `mut` place in place, copying only when the bytes are shared. |
| `()` | the unit value `()` | Type of statements and of functions without `->`. |
| `List[T]` | growable sequence | A value: assigning or passing it never shares mutation (section 8). |
| `Array[T, N]` | exactly `N` elements | A value type stored inline, like a struct. `N` is an integer literal, or a type parameter that stands for one (section 4). |
| `Simd[T, N]` | `N` lanes of `T`, worked on together | A vector for SIMD instructions, a value type like `Array`. The lane type `T` is `Int`, `Int8` to `Int32`, `UInt8` to `UInt64`, `Float`, `Float32` or `Bool`, and `N` is 2, 4, 8, 16, 32 or 64, with at most 64 bytes in all (E0102): `Simd[Float32, 16]`, `Simd[UInt8, 64]` and `Simd[Int, 8]` are the widest. `N` is a literal, or a function's type parameter, as for `Array` (`fn dot[N](a: Simd[Float32, N], b: Simd[Float32, N]) -> Float32`): each call checks that the lanes it passes fit (E0201, "`widen` makes `Simd`s of `N` lanes up to 8 bytes each, and 16 of them are 128 bytes, more than 64"), against the widest lane the signature gives `N`, so a body cannot make a `Simd` of `N` lanes wider than the signature's, nor one of `N` lanes when the signature has none (E0102). Made from a list literal of exactly `N` lanes where a `Simd` is expected (`let v: Simd[Int32, 4] = [1, 2, 3, 4]`), from `splat(x)`, every lane `x`, from an `Array[T, N]` with `simd(a)`, or read from `Bytes` or a `List` with `simd(src, at)` and written back with `put_simd(at, v)` on either; read with `v[i]` (lanes are not assigned one by one, E0209) and `v.to_array()`. The arithmetic and bitwise operators work lane by lane, with each lane's result what the scalar operator gives it, but that lanes wrap where a scalar would overflow; they panic on division by zero and shifts as section 5 says; a scalar on the right goes in every lane (`v * 2.0`). Compiled to the C compiler's vector types for the portable target, so the machine's vector instructions where it has them; no build depends on one. Prints as `simd([1, 2, 3, 4])`. |
| `(A, B)`, `(A, B, C)`, ... | tuples of 2 to 8 values | Written `(1, "a")`, read with `.0`, `.1`, unpacked with patterns. |
| `Map[K, V]` | keys to values | Keys are the integer types, `Str`, `Bytes`, `Bool`, or tuples, structs and enums made of them (E0113). A value, like `List`; iterates in insertion order. |
| `Option[T]` | `Some(T)`, `None` | From the prelude. |
| `Result[T, E]` | `Ok(T)`, `Err(E)` | From the prelude. |
| `IoError` | `Denied(Str)`, `Failed(Str)`, `NotFound(Str)`, `AlreadyExists(Str)`, `TimedOut(Str)`, `Refused(Str)`, `Closed(Str)`, and it may gain more | Error type of every capability operation: what each means is in section 4 (Error). |
| `HttpResponse` | `{ status: Int, headers: Map[Str, Str], body: Str }` | From the prelude; returned by `Net.get`. |
| `ProcessOutput` | `{ code: Int, stdout: Str, stderr: Str }` | From the prelude; returned by `Exec.run` and `Process.wait`. |
| `fn(A, B) -> R` | functions and closures | `fn(A, B)` without `-> R` returns `()`, as a function declared without `->` does. |
| `Chan[T]` | a channel between tasks | Created with `channel(capacity)` (section 10). |
| `Atomic` | an `Int` tasks share | Created with `atomic(n)`; changed in place, atomically (section 10). |
| `Shared[T]` | a value tasks share, behind a lock | Created with `shared(v)`; read as snapshots, changed by `set` and `update` (section 10). |
| `Handle` | `{ addr: Int }` | From the prelude: an opaque C pointer, for foreign functions (section 9). |
| `FileInfo` | `{ size: Int, modified_ms: Int, is_file: Bool, is_dir: Bool, .. }` | From the prelude; returned by `Fs.info`. It may gain fields (section 18). |
| `Template[V]` | `{ parts: List[Str], values: List[V] }` | From the prelude; what a tagged string gives its tag (section 2). |
| `Root`, `Net`, `Fs`, `Stdout`, `Stderr`, `Clock`, `Listen`, `Listener`, `Conn`, `UdpConn`, `UdpListener`, `UdpPeer`, `Rand`, `Stdin`, `Env`, `Exec`, `Process`, `Foreign`, `Signals`, `Ui`, `Faults` | capabilities | Cannot be created by programs; can be passed, returned and stored in struct fields, enum payloads and collections (section 9). |
| user `struct` and `enum` | | Optionally generic (section 4). |

There is no separate character type: a character is a `Str` holding one UTF-8 code point, and its number an `Int`. `s.chars()` gives them as a `List[Str]`, `for c in s.chars() { ... }` visits them, `s.bytes()` gives the bytes (section 11), and the `unicode` module the code points, full case mapping, case folding and the normal forms NFC and NFD (section 19). One type for text keeps the API small; `len()` still counts bytes.

`lo..<hi` is the `List[Int]` from `lo` up to but not including `hi`, empty when `hi <= lo`. It counts in loops, `for i in 0..<n { ... }`, without building the list, and is a list everywhere else: `(1..<4).map(|x| x * x)`. There is one form, exclusive, spelled `..<` as in Swift and Kotlin so it cannot be misread; for an inclusive end write `0..<n + 1`.

### Tuples

```
fn divmod(a: Int, b: Int) -> (Int, Int) {
    (a / b, a % b)
}

let (q, r) = divmod(17, 5)        // unpack into names; `_` skips one
let t = (1, "one", 1.5)
t.0 + 1                           // fields by position
for (n, s) in [(1, "a"), (2, "b")] { ... }
```

Tuples compare and print like structs: `(1, "a") == (1, "a")`, and `(1, "a")` prints as `(1, "a")`. `let` and `for` can only unpack into names and `_` (in tuples and struct patterns); `match` takes any patterns, such as `(true, 0)`.

### Maps

```
let mut counts = map()                    // or map([("a", 1), ("b", 2)])
for w in words {
    counts[w] = counts.get(w) ?? 0 + 1
}
counts["the"]                             // panics if the key is missing
for (w, n) in counts.entries() { ... }    // in insertion order
```

`m[k] = v` inserts or replaces and needs a `mut` place, like `push`. An entry can also be changed in place through its key: `m[k].hits = m[k].hits + 1`, `m[k].names.push(n)`, `m[a][b] = v` for a map of maps. Those need the key to be there and panic like `m[k]` when it is not; only `m[k] = v` adds a key.

A key is an `Int`, `Str`, `Bytes` or `Bool`, or a tuple, struct or enum made of them, compared by value: `grid[(x, y)]`, `seen[Pos { x, y }]`. `Float` (NaN is not equal to itself), lists, maps and capabilities cannot be keys, nor can a struct or enum that holds one (E0113). Iteration (`keys`, `values`, `entries`) and printing follow insertion order, the same in both backends; replacing a value keeps its key's position, and removing then re-inserting moves it to the end. Two maps are equal when they hold the same entries, in any order.

There is no null and no implicit conversion between types: `Int` and `Float` never mix without `to_float()` or `to_int()`.

Inference is local. Function parameters always carry types, and a missing parameter type is error E0008. Types inside a body are inferred, with annotations where needed: `let xs: List[Int] = []`. A value whose type cannot be determined where it is used is error E0207. So is a call that leaves a bounded type parameter without a type, as `names([])` of `fn names[T: Named](xs: List[T])` does. One bounded by `Error` alone is then a `Str`: in `tried(|n| Ok(n))` of `fn tried[T, X: Error](body: fn(Int) -> Result[T, X])` no error is ever made, so its type does not matter.

## 4. Declarations

A file is a sequence of `use` lines and `fn`, `struct`, `enum`, `interface` and `type` declarations, in any order (put `use` first by convention). Section 18 covers modules.

```
struct Pair[A, B] {
    first: A,
    second: B,
}

enum Shape {
    Circle(Float),
    Rect(Float, Float),
    Point,
}

fn swap[A, B](p: Pair[A, B]) -> Pair[B, A] {
    Pair { first: p.second, second: p.first }
}
```

- A function without `-> T` returns `()`.
- A parameter can have a default value, used when a call leaves the argument out: `fn join(xs: List[Str], sep: Str = ", ")` is called `join(xs)` or `join(xs, " | ")`. A default is a constant (a number, a plain string, `true`, `false`, `None` or `[]`), anything else is E0123. It is checked once, where the function is declared, so the parameter's type cannot use the function's type parameters (E0123). Parameters with defaults can come anywhere: the ones before a later required parameter are filled by name, `f(b: 2)`. Methods take defaults too; foreign functions and interface methods do not. A function used as a value (`let g = join`) has its full type, `fn(List[Str], Str) -> Str`, and every argument is passed.
- A parameter can be `mut`, `self` included: `fn roll(mut seed: Int) -> Int`. Inside the function it is a `mut` variable for the length of the call, and it is the caller's place: each change the function makes to it lands there as it is made. The call writes the argument `mut place`, `roll(mut seed)`, where the place is anything an assignment can have on its left (section 6: a variable, a field, a list or array element, a map entry, or a path through them) and its root is `mut` (E0205). The place has exactly the parameter's type, with no conversion (E0201). The receiver of a `mut self` method is the place and takes no marker (Methods, below). The marker matches the parameter: `mut` on an argument whose parameter is not `mut`, or whose callee has no `mut` parameters (a variant, a built-in function or method), and a missing `mut` where the parameter is `mut`, are E0213, with a fix that removes or adds it; a value piped with `|>` cannot be passed as `mut`. When the callee returns, panics or is cancelled, the place holds what it has written so far, and a `defer` in the caller or the callee sees that. Storing the parameter, returning it, capturing it in a closure or sending it on a channel takes a copy, as for any variable (section 8), and a closure cannot assign it (E0205). A `mut` parameter cannot have a default (E0123), and `main` cannot have one (E0303). Wherever a parameter is declared it can be `mut`, except in a test (E0003): in a function or method, in an interface method, `mut self` included (Interfaces, below), in a closure, written with its type, `|mut a: Acc|` (section 5), and in a foreign function (section 9). A function type marks them too: `fn(mut Acc, Int)`.
- The `mut` places of one call may not overlap (E0214): `swap(mut a, mut a)` and `fill(mut s, mut s.items)` are refused, and so is `s.add(mut s.items)` for a `mut self` method. Distinct fields of one value do not overlap, `swap(mut p.x, mut p.y)`; two elements of one list or entries of one map count as overlapping, since their indexes are not known when checking: take them out, call, and put them back. The other arguments of the call, outside closures, may not change one of its `mut` places either, through a `mut` argument or `push` of their own (`f(mut a, g(mut a))`) or by assigning it (`f(mut a, { a = 1; 2 })`), and an index of a `mut` place may not assign a variable that another index of the same place reads; make that call or assignment first, on its own line. A plain argument may name a `mut` place: `f(mut xs, xs)` passes the plain one as it is before the call.
- A function with `mut` parameters is a value like any other, of a function type that marks them: `let g = roll` has type `fn(mut Int) -> Int` and is called `g(mut seed)`, and a parameter `f: fn(mut Acc, Int)` is called `f(mut acc, x)`, by the rules above. `fn(mut Int) -> Int` and `fn(Int) -> Int` are different types, and neither converts to the other (E0201). A type parameter is never `mut`, so `xs.map(roll)` is E0201: `fn(mut Int) -> Int` is not `fn(T) -> U`. A method declared `mut self` can only be called, never used as a value (E0215), like `push` and `remove`: `let f = buf.add` would hold a copy of `buf` and change only that. Call it where it is needed, or wrap the call in a closure that takes the value as `mut`: `|mut b: Buf, x: Int| b.add(x)`.
- The body's last expression, without `;`, is the return value. `return e` returns early.
- Generic parameters go in `[...]` after the name. They are instantiated at each use and are never written at call sites: `swap(p)`.
- A generic function is compiled once for each list of type arguments it is used with, so a generic function that calls itself, directly or through other generic functions, does so with its own type parameters, swapped ones or fixed ones: `walk(rest)`, `swap(y, x)`, `f(1)`. One whose type arguments grow at each call, `fn f[T](x: T, n: Int)` calling `f([x], n - 1)`, or `f[T]` calling `g(Some(x))` that calls `f` back, is E0118: an `f[Int]` calls an `f[List[Int]]`, which calls an `f[List[List[Int]]]`, a new copy at each level. The error is on the first such call in the function. Calling another function once with a type that grows, `leaf([x])`, is fine. The same goes through a method called on a value of a bounded type parameter, which runs the method of whatever type the parameter stands for: `go[W: Walk]` calling `w.walk()`, where `Box[T]`'s `walk` calls `go(Box { v: self })`, makes each `go[Box[T]]` need a `go[Box[Box[T]]]`. There `go(self)` or `go(self.v)` is fine: it comes back to types already made.
- A type parameter written as an array's size stands for a length, inferred at each call: `fn sum[N](xs: Array[Int, N]) -> Int` takes an array of any length, and `fn first[T, N](xs: Array[T, N]) -> T` any element type too. Inside, `xs.len()` is that length. The function is compiled once per length used, like the rest of generics. A parameter cannot be both a length and a type (E0102), and it is not a value: use `xs.len()`.
- Struct fields and enum payloads can hold capabilities: `struct Client { net: Net, base: Str }`. The authority a type holds through its fields is tracked wherever the type goes (section 9). They can hold functions too: `struct Handlers { on_get: fn(Str) -> Str }`. A function stored in a field is called with brackets, `(h.on_get)("/")`, because `h.on_get("/")` is a method call (E0105). A struct may have a field and a method of the same name: `(h.f)(x)` calls the field, `h.f(x)` the method, and `h.f` as a value is the field. A type holding a function, directly or through its fields, follows the rules for functions: it cannot become `dyn`, be a map key or be compared with `==`, and a function taking one runs callbacks (section 9). They cannot hold a channel, `Atomic` or `Shared` (E0305), which could carry shared state out of sight, however deep: not in a `List[Chan[Int]]` field either. A type argument of a generic struct or enum is what its fields hold, so the same rule applies to it wherever the type is written (`fn f(b: Box[Atomic])`), made (`Box { item: atomic(0) }`, a variant constructor) or returned by a generic function with this use's type arguments (`wrap(atomic(0))` where `fn wrap[T](x: T) -> Box[T]`). `Option`, `Result`, tuples, lists and maps hold values, so `Some(atomic(0))` and `[|| 1]` are fine.
- Defining the same type, function, field or variant twice is error E0106.
- A field is written `pub name: Type` to let other modules name it, and is private to its file otherwise; a `..` after the last field or variant says the type may gain more. Both matter only to other modules, so a program in one file needs neither (Private fields and Types that may grow, section 18). `pub` goes after the attributes written before the name, and `..` comes last.
- A struct field can name its key outside Limen, for `json`, `yaml` and `sql` (section 19), with the `@key` attribute: `current_context: Str @key("current-context")`. The conversions read and write the field by its key, and their errors name it ("`current-context` is missing"); everywhere else the field is `current_context`: literals, patterns, field access, printing and `==` use its name. A field without a key is its own key, so two fields with one key, `a: Int @key("b"), b: Int`, are E0124 ("fields `a` and `b` both have the key `b`"). An enum's variant can have a key too, `Moved(Move) @key("moved")`, which json, yaml and toml write in place of its name; two variants with one key are E0124. The old form, `current_context: Str as "current-context"` after the type on the field's line, is no longer read: it is E0130, with a fix that rewrites it as `@key`, and `limen fmt --write` rewrites every one in a file (on the next line `as` is a field named `as`).
- Types can be recursive through an enum, a `List` or a `Map`, which hold their contents indirectly: `struct Node { value: Int, next: Option[Node] }`, `enum Tree { Leaf, Node(Tree, Tree) }`, `struct Dir { files: List[Dir] }`. A struct stores its fields inline, so one that contains itself through structs, tuples or arrays alone would be infinitely large (E0114). There is no `box`: those types are the indirection.
- A struct or enum that holds itself, directly or through other types, holds itself with its own type parameters or with fixed ones: `enum Tree[T] { Leaf(T), Node(List[Tree[T]]) }`, or `S[T]` holding `Option[S[Int]]`. One whose type arguments grow at each level, `enum Nested[T] { Leaf(T), More(Option[Nested[List[T]]]) }`, or `A[T]` holding `B[T]` that holds `A[List[T]]`, is E0117: a `Nested[Int]` holds a `Nested[List[Int]]`, which holds a `Nested[List[List[Int]]]`, a new type at each level, and the compiler makes code for each type it uses. The error is on the field or variant whose arguments grow.

### Variants that fix a type

A variant of a generic enum can say which type it makes, with `->` after it:

```
enum Expr[T] {
    Num(Int) -> Expr[Int],
    Flag(Bool) -> Expr[Bool],
    Add(Expr[Int], Expr[Int]) -> Expr[Int],
    Eq(Expr[Int], Expr[Int]) -> Expr[Bool],
    If(Expr[Bool], Expr[T], Expr[T]),
}

fn eval[T](e: Expr[T]) -> T {
    match e {
        Num(n) => n,                          // here `T` is `Int`
        Flag(b) => b,                         // and here `Bool`
        Add(a, b) => eval(a) + eval(b),
        Eq(a, b) => eval(a) == eval(b),
        If(c, a, b) => if eval(c) { eval(a) } else { eval(b) },
    }
}

eval(If(Eq(Num(1), Num(1)), Num(10), Num(20)))   // 10, an Int
```

`Num(1)` is always an `Expr[Int]`, so `Add(Flag(true), Num(1))` is a type error where it is written, and `eval` has no case for it. Other languages call these GADTs. They suit an interpreter, a query builder, or a protocol whose states are types.

- **The type** after `->` is the enum itself (E0180). In place of each type parameter it has that parameter, left open, or a type without type parameters: `Int`, `List[Str]`, `Expr[Int]`. A variant without `->` leaves them all open.
- **In an arm** whose pattern names such a variant, the type parameters are what the variant says, for everything in scope: with `x: T`, `Num(n) => n + x` is right. It ends with the arm. A guard and a nested `match` know it too; an arm of several alternatives, `A | B`, does not.
- **Exhaustive** means the variants the type can have: a `match` on an `Expr[Int]` needs no arm for `Flag`, and one that has it is E0181. Of two values, `match (a, b)` with `a` and `b` both `Expr[T]`, a `(Num(_), Flag(_))` cannot be, and is not asked for.
- **The type must be known**: a closure parameter that nothing gives a type, matched with such a variant, is E0181. A `match` whose arms give different types, as `eval`'s do, needs its type from outside: a function's result, or the annotation of a `let`.
- It prints and compares as any enum does, and can `@derive(eq, ord, hash, show)`. It has no default, no shape and no JSON (E0132, E0212), which could make a variant that the type cannot have, and an `@export` function cannot take one (E0334).

### Contracts

A function can say what it needs and what it promises, between its signature and its body: `requires c` and `ensures c`, each followed by a condition, a `Bool`, one a line, as many as needed, in any order. The body's `{` then goes on a line of its own.

```
fn clamp(x: Int, lo: Int, hi: Int) -> Int
    requires lo <= hi
    ensures lo <= result && result <= hi
{
    if x < lo { lo } else if x > hi { hi } else { x }
}

fn push_all(mut xs: List[Int], ys: List[Int])
    ensures xs.len() == old(xs.len()) + ys.len()
{
    for y in ys { xs.push(y) }
}
```

- A `requires` reads the parameters and is checked when the function is called, before its body. An `ensures` reads the parameters, `result`, the value returned, and `old(e)`, which is `e` as it was on entry; it is checked when the function returns, however it returns. `requires` and `ensures` are words only here, so they stay usable as names.
- A condition only computes. It may use operators, fields, built-in methods, closures and calls of functions, and read the parameters, but not one that holds a capability, a function or a channel, and it may not use `?`, pass a `mut` place or start tasks (E0142). So a check never acts on the world, and a program that holds its contracts behaves the same without them.
- Values are copies (section 8), so only a `mut` parameter can differ on return from what it was on entry: `old(e)` must read one, and appears only in an `ensures`, not inside another `old` (E0143). A function with an `ensures` cannot have a parameter named `result` (E0143), and a generator cannot have one (E0144): its values come after the call has returned.
- A condition that does not hold is a mistake in the program, not an error to handle, so it panics, as `assert` does, and `catch` sees it. The message names the condition and the values it compared: `requires failed: i < xs.len() (i = 5, xs.len() = 3)`. A failed `requires` is reported at the call, which broke it; a failed `ensures` at the function, which did. A condition is checked one `&&` part at a time, left to right, and the message names the part that failed. A call through a function value or an interface checks the function's own `requires` on entry instead, and reports it at the function; so does a call of a function with a `mut` parameter, and of an interface method with one, `mut self` included.
- An interface method can have contracts too, written the same way under its signature, before a default body if it has one. They hold around every call made through the interface, on a bounded value (`fn show[T: Shape](s: T)`, `s.area()`) or a `dyn` value, whichever method runs: the type's own or the default. A failed `requires` is reported at the call, a failed `ensures` at the interface's method. The type's method keeps its own contracts, checked as well, so both apply; neither replaces the other, and nothing compares them. A call on a value of the type itself, `circle.area()`, checks only the type's own, since nothing in the type says that it is a `Shape` (Interfaces, below). In the interface's contracts `self` is the value, and a condition can call the interface's methods on it, `requires i < self.size()`. A type whose value holds a capability, a function or a channel cannot be used for an interface whose contracts read `self` (E0142, where it is used), since its methods could then act from a check; a `dyn` value never holds one.

```
interface Stack[T] {
    fn size(self) -> Int
        ensures result >= 0
    fn get(self, i: Int) -> T
        requires 0 <= i && i < self.size()
}
```

- A foreign function (section 9) can have contracts too, under its declaration in the `foreign` block. They read the parameters a call passes (not an `Out`, which C writes, nor a callback: E0142), and in an `ensures` `result` is what the call gives, with its `Out`s (`result.0`, `result.1`), and `old(e)` reads a `mut` parameter as it was before the call. A failed `requires` is reported at the call, a failed `ensures` at the declaration: C broke it.

```
foreign "c" {
    fn abs(n: Int32) -> Int32
        requires n != -2147483648.to_int32()
        ensures result >= 0.to_int32()
}
```

- **A contract is proven or checked.** A development build (`limen run`, `limen test`, `limen build --dev`) makes every check. A release build leaves out those the compiler has proven: every `requires` of a call, where they hold however the program gets there, and a function's `ensures`, where they hold wherever it returns. What it could not prove is checked as the program runs, so an unproven contract never stops a build, and a build never depends on how much was proven.

- `@proven` on a function or a method makes the proof a rule. Each call in it has to be shown to keep the `requires` of what it calls (E0175), and it has to be shown to keep its own `ensures` (E0176), in `limen check` and in every build. `limen check --prove` asks the same of all of a program's own functions, and changes no build; it says how many contracts it proved.

```
fn at(xs: List[Int], i: Int) -> Int
    requires 0 <= i && i < xs.len()
{
    xs[i]
}

@proven
fn total(xs: List[Int]) -> Int {
    let mut sum = 0
    for i in 0..<xs.len() { sum = sum + at(xs, i) }
    sum
}

@proven
fn last(xs: List[Int]) -> Int {
    at(xs, xs.len() - 1)   // E0175: `0 <= i` is not shown, xs may be empty
}
```

- A proof takes one function at a time. It knows the function's own `requires`, the `ensures` of what it calls (never their bodies), refined types' ranges, and what the way there tested: `if`, `while`, `match`, `assert`, an `&&` or `||` before it, and that an operation which would have panicked did not. On integers it reasons about sums and multiples by a constant, and about `/`, `%`, `min`, `max` and `abs`; on lists, strings and maps about their lengths and the built-in methods that change them. In a loop it keeps what holds at the start and is kept by each round, such as a counter that stays within a length; where it needs more, an `assert` at the top of the body says it. It knows little of a product of two unknowns, and almost nothing of floats. The amount of work is fixed and counted in steps, so the answer is the same on every machine; a function that is too long for it has nothing proven, which is E0175 with `@proven`. An `assert` is always checked as the program runs: it is how to hand the compiler a fact it cannot see.

- Some of this is also used for `xs[i]`, in every release build: a bounds check goes away where simple facts show the index is in range. The facts are comparisons, between variables, their fields, the lengths of lists, strings, maps and arrays, and integer literals: the `requires` of the function being compiled, the range of each parameter whose type is refined (`i: Small`, with `type Small = Int where 0..<3`, gives `0 <= i` and `i <= 2`; a `len` refinement says it of `s.len()`), the condition of an `if` in its `then` branch, and `lo <= i` and `i < hi` in the body of `for i in lo..<hi`, each until something changes a variable it reads. A condition is shown when each of its `&&` parts is such a comparison and a fact states it, as strongly or more (`i < n` shows `i <= n`), or it compares literals, or says a length is at least 0. So `get(xs, i)` checks nothing inside `for i in 0..<xs.len()` or `if i < xs.len()`, nor when it is `get(xs, 2)` and the `requires` is `i >= 0`. Inside the body, the same facts drop the bounds check of `xs[i]`: `requires 0 <= i && i < xs.len()` makes `xs[i]` read without one.

### Attributes

An attribute is `@` and a name, with no space between, and its arguments in brackets. On an item it goes before it, on the same line or the lines above (above `pub`). On a struct field or an enum variant it goes after the type, or after the variant and its payload, on that line: an attribute on the next line is the next field's. It may also go before the name, the older place; `limen fmt` moves it. Those before and after are one list, so one given on both sides is E0127.

```
@deprecated("use load_all")
pub fn load(path: Str) -> Result[Config, Str] { ... }

pub struct ObjectMeta {
    pub resource_version: Option[Str] @key("resourceVersion"),
    pub generate_name: Option[Str] @key("generateName") @deprecated("set name"),
}
```

- The set is closed: every attribute is defined by the compiler and listed here. An unknown name is E0125, naming the closest known one, so a misspelt attribute never silently drops its meaning.
- Arguments are literals only: a plain string on one line without interpolation, an integer, `true` or `false`, and for `@field` a kind (below). `@derive` alone takes names. A wrong kind or count is E0128.
- Each attribute says where it may go; elsewhere is E0126.
- Each is given at most once on one declaration (E0127).
- An attribute never changes what a program computes, except through the conversions it is defined for, the functions `@derive` writes, and the cleanups of a `@must_finish` value, which run only while it is unfinished.

| Attribute | On | Meaning |
|---|---|---|
| `@key("k")` | a named struct field or an enum variant | the field's key in json, yaml, toml and sql, or the variant's in json, yaml and toml; not empty |
| `@tagged("type")` | an enum, not a `bits` type | json, yaml and toml write a value as one object whose member of that name says which variant it is, with the variant's fields beside it: `{"type": "moved", "x": 1}` (section 19, json); not empty |
| `@deprecated("msg")` | a function or method, struct, enum, interface, type alias, named struct field or enum variant | the item is on its way out; the message says what to use instead |
| `@tag("word", ...)` | a named struct field, or a struct | a library's own words for the field or the struct, one or more plain strings, none empty and none twice (E0128). They change nothing of the program: a field's are in its shape (Derive, below, and section 19, `shape`), where a library reads them, and `limen gen` reads those that start with `crd.`, a struct's too (section 17). A library names its words after itself, `@tag("table.skip", "table.width=12")`, so that two libraries' do not meet |
| `@field(n)`, `@field(n, kind)` | a named struct field, or an enum variant with at most one value | the field's or variant's number in protobuf (section 19, protobuf), and how it writes a number, `sint`, `fixed`, `sfixed` or `float`, not on a variant without a value: 1 to 536870911 and not 19000 to 19999 on a field or a variant with a value (a oneof's), 0 to 2147483647 on another variant (E0128 otherwise), unique within its struct or enum (E0124; a variant without one has its index) |
| `@value(n)` | an enum variant without a payload | the number a `bits` type (Bits types, below) writes the variant as, instead of its place in the enum |
| `@encode`, `@decode` | a function with a body that is not a method, at most one of the two | the function converts a type to (`@encode`) or from (`@decode`) its representation in json, yaml, sql and protobuf (section 19, json); no arguments |
| `@const` | a function with a body, no parameters and no type parameters, that is not `main` | the compiler runs it, and a call gives the value it had (section 14); no arguments |
| `@proven` | a function or method with a body | its contracts, and those of what it calls, have to be proven when the program is checked (Contracts, below); no arguments |
| `@export` | a function with a body that is not a method | a WebAssembly build makes the function callable from JavaScript (section 17, WebAssembly); no arguments. Elsewhere it changes nothing |
| `@os("linux", ...)`, `@arch("arm64", ...)` | a function or method, struct, enum, interface, test, bench or fuzz test, or a `foreign` block | the platforms the item is for: systems of `linux`, `macos`, `wasi` and `bare`, processors of `x86_64`, `arm64`, `wasm32`, `arm32` and `riscv32`, each named at most once; another word is E0128 (Platforms, below) |
| `@derive(name, ...)` | a struct or an enum, not a C struct | what the compiler checks or writes for the type (Derive, below): `eq`, `ord`, `hash`, `show`, `default`, `shape`, at least one, each at most once (E0128); another name is E0131 |
| `@must_finish` | a struct or an enum, not a C struct, a `bits` type or a device | each value of the type must be finished with, or the program does not compile (Values that must be finished, below); no arguments |

A use of a deprecated item from another file than the one that declares it is warning W0003, "`load` is deprecated: use load_all", at the name as written: a call or a function used as a value, a type in a signature, a struct literal or pattern, a field read or set, a method call, a variant built or matched, an interface as a bound or `dyn`, an alias. Each written use is reported once. Uses inside the declaring file are not reported, so a module can keep using what it retires; `limen check --json` carries the warning like any other, and the program builds and runs the same.

`limen fmt` puts an item's attributes on their own line above it, each on its own, and a field's or variant's on its line after it, `@key` first, then `@field`, then `@value`, then `@tag`, then `@deprecated`.

### Platforms

Most code runs anywhere Limen does. Some is for one system or processor: a foreign function only Linux's C library has, a struct with the layout of macOS's `struct stat`. `@os` and `@arch` say so:

```
@os("linux")
foreign "c" {
    fn epoll_create1(flags: Int32) -> Int32
}

@os("linux")
fn page_size() -> Int { 4096 }

@os("macos")
fn page_size() -> Int { 16384 }

fn backend() -> Str {
    match platform.os {
        Linux => "epoll",
        MacOS => "kqueue",
        Wasi => "timers",
        Bare => "interrupts",
        Ios => "kqueue",
    }
}
```

- `@os` names systems, `linux`, `macos`, `wasi`, `bare` and `ios`; `@arch` names processors, `x86_64`, `arm64`, `wasm32`, `arm32` and `riscv32`. WebAssembly is the system `wasi` on the processor `wasm32`, a microcontroller is `bare`, no system at all, on `arm32` or `riscv32`, and none of these goes with another: `@os("wasi")` alone says it, and `@arch("arm64")` is for Linux, macOS and iOS, which has no other processor. An app in the simulator is on `ios` too. An item with both is for those systems on those processors. An item with neither is for every platform. On a `foreign` block they apply to each declaration in it, which may narrow them with its own.
- A method without its own is for the platforms of its receiver's type.
- `platform.os` and `platform.arch` are the platform the program is built for, values of the prelude's `enum Os { Linux, MacOS, Wasi, Bare, Ios }` and `enum Arch { X86_64, Arm64, Wasm32, Arm32, Riscv32 }`. A local variable or module named `platform` hides them.
- **Checking.** Every platform's code is checked, whatever machine the compiler runs on. An item is used (called, named as a type, built, matched, a method called) only in code that runs on no other platforms than it is for: an item marked the same or narrower, or a branch that only runs there. The branches that narrow are the `then` of an `if` whose condition is `platform.os == V` or `!=`, or `platform.arch` compared the same way, or such comparisons joined with `&&` (any other part of the `&&` changes nothing), with `!` before it swapping the two; the `else` of such an `if` when the whole condition is one comparison; and each arm of a `match platform.os` or `match platform.arch`, for the variants its pattern names (`_` and a name: those the arms before it left). Another use is E0160, at the use.
- **One declaration per platform.** A function may be declared more than once when the declarations' platforms do not overlap. They have the same signature (E0161), so a call made where several of them can run is checked against any one; a call is fine where the platforms it runs on are all covered by one of them or another. Any other name declared twice is E0106 as before.
- **Building.** A build keeps the items for the platform it is made for, the machine `limen` runs on or the one `limen build --target` names (section 17), and leaves the rest out, as if they were not written; in a narrowed branch or arm that cannot run there, the code is left out too (it would panic, and never runs). So a program uses a foreign function that only one system's C library has without failing to link on the other. `limen run`, `test` and `eval` build the same way. `limen check`, the editor and `limen caps` see every platform's items; `limen caps` says which platforms a function is for. A test or bench for other platforms is not run, and `limen test` says it was skipped.

### Derive

Every type already has the structural operations: `==` and `!=` on any type that holds no function, capability, channel or `dyn` value, `<` and `sort()` on the ordered types, use as a map key (section 5, section 3), and printing by interpolation (section 13). No attribute turns them on, and none can change what they do. `@derive(...)` on a struct or an enum asks for what is left: a promise, checked where the type is declared, that it has one of those, and three things the compiler writes.

```
@derive(eq, ord, show, default)
pub struct Config {
    pub name: Str,
    pub port: Int,
    pub tags: List[Str],
    pub retry: Option[Int],
}

fn main(root: Root) {
    let c: Config = default()
    root.stdout.print(c.to_str())      // Config { name: "", port: 0, tags: [], retry: None }
}
```

| Name | What it does |
|---|---|
| `eq` | writes nothing. Every field, or every variant's values, must have `==`: no function, capability or `dyn` value in them (E0132). |
| `ord` | writes nothing. Every field or value must be ordered; a type parameter among them needs the bound `Ordered` or `Key` (E0132). |
| `hash` | writes nothing. Every field or value must be usable as a map key; a type parameter among them needs the bound `Key` (E0132). |
| `show` | writes the method `fn to_str(self: T) -> Str { "{self}" }`, the text interpolation gives (section 13). The type then has a `to_str` to call, satisfies an interface that asks for one, and can be a `dyn` value of it. A type with a `to_str` of its own cannot also derive it (E0106). |
| `default` | writes the type's default value, which `default()` makes (below). |
| `shape` | writes the type's shape, a `shape.Of[T]` that `shape.of()` gives (below, and `shape` in section 19): what the type is made of, and a way to take a value apart and build one. A library converts any type through it. |

- `eq`, `ord` and `hash` are for the reader and for the day a field is added: without them a `Float` added to a struct used as a map key is an error at each use, far from the cause; with `@derive(hash)` it is also one at the struct, naming the field. They never change how values compare, order or hash.
- **The default** of a struct is each field's default, and of an enum its first variant, which must hold nothing (E0132 otherwise: "put such a variant first"). A field's default is decided by its type as written: `0` for the integer types, `0.0` for `Float`, `false`, `""`, empty `Bytes`, an empty `List` or `Map`, `None` for an `Option`, `()`, a tuple of its items' defaults, and for a struct or enum with `@derive(default)` its default. A field of any other type has none, and the `@derive(default)` is E0132 naming it: a type parameter (nothing says what its default is), a struct or enum without `@derive(default)`, a `Result`, an array, a function, a capability, a `dyn` value.
- **`default()`** is a built-in function without arguments (E0107) that makes the default of the type expected where it is written: `let c: Config = default()`, a function's result, an argument, a field's value, a list's item. The type must be a struct or enum with `@derive(default)`, `Box[Int]` as well as `Config`; where it is not known, is a type parameter, or is any other type, it is E0133. To change some fields, copy it: `let c: Config = { default() with port: 8080 }`. It works in other modules too, private fields or not: deriving it is how a type's author lets them make one. A function of the program's own named `default` is called as usual.
- The functions are written when the modules have loaded, in the type's module, `pub` when the type is, with its type parameters and their bounds. `limen derive FILE` prints them (section 17).
- **The shape** of a struct is its name and its fields, each with its key (its `@key`, or its name), its type's shape and its tags (its `@tag(...)`'s strings, or none); of an enum, its name and its variants in order, each with the shapes of what it holds. The function written for `User` returns a `shape.Of[User]`, and the one for `Box[T]` takes the shape of `T`: `fn shape[T](t: shape.Of[T]) -> shape.Of[Box[T]]`. Every field, and every value a variant holds, must have a shape (E0132 naming the first that has none, as `default` does): the integer types, `Float`, `Float32`, `Bool`, `Str`, `Bytes`, a `Simd`, a `List`, `Map`, `Option` or `Result` of types that have one, a tuple of two to four, a type parameter, and a struct or enum with `@derive(shape)`. A function, a capability, a channel, an array, a `dyn` value, `()` and a longer tuple have none, in a field or anywhere inside its type, so a shape is data and never carries authority. Neither has a struct with a field private to another module (section 18): a shape reads and builds every field, and neither has an enum without variants.
- **A type that holds itself**, directly or through other types (`struct Tree { kids: List[Tree] }`, `enum Json { Arr(List[Json]), Obj(Map[Str, Json]), .. }`, or `Dir` and `File` holding each other), has a shape. Where its description reaches it inside itself, it is `shape.Again("Tree")`, which names the nearest type of that name around it, so a description is finite: `Tree`'s is `Struct("Tree", [Field { name: "kids", ty: List([Again("Tree")]), .. }])`, and `File`'s holds `Dir`'s whole, with `Again("File")` inside it. Its conversions make the shape again for each level of a value they convert, and the function written for it takes one more parameter, the names of the types whose shapes are being made around it, `path: List[Str]`, which `shape.of()` and the shapes of other types pass. It must hold itself with its own type parameters, as `Node[T]` holds `Option[Node[T]]`: one that holds itself with others (`struct N[T] { n: List[N[Int]] }`) is E0132 ("field `n` holds a `N` with other type arguments"), and one whose arguments grow at each level (`Nested[List[T]]`) has no type at all (E0117, above).
- **`shape.of()`** is the standard library's function (section 19, `shape`) that gives the shape of the type expected where it is written: `let s: shape.Of[User] = shape.of()`, or an argument, `table.write(users, shape.of())`. The type may be any that has a shape, `List[User]` and `Map[Str, (Int, User)]` as well as `User`. Where it is not known, is a type parameter (a generic function takes the `shape.Of[T]` as a parameter instead), or holds a struct or enum without `@derive(shape)`, or a struct with a field private to another module, it is E0133. The shape's function is written only in a program that uses the `shape` module, since nothing else can reach it; the declaration is checked either way.
- A library does not add a name to `@derive`: the set is the compiler's, like the attributes'. A library that converts types (to CSV rows, to a wire format, to a form's fields) takes a `shape.Of[T]`, and one `@derive(shape)` on a type serves them all. It is ordinary generic Limen, and the compiler knows nothing of it.

### Values that must be finished

Some values are a promise: a transaction is to be committed or rolled back, a lease given back. `@must_finish` on a struct or an enum makes the compiler hold the program to it. Each value must be handed on, exactly once, on every way the program can go:

```
@must_finish
pub struct Tx { pub Db, begun: () }

pub fn commit(self: Tx) -> Result[(), IoError] {
    let Tx { Db: db, .. } = self
    ...
}

fn pay(db: sql.Db, from: Int, to: Int) -> Result[(), IoError] {
    let tx = db.begin()?
    errdefer tx.rollback()
    tx.exec(sql"UPDATE accounts SET cents = cents - 100 WHERE id = {from}")?
    tx.exec(sql"UPDATE accounts SET cents = cents + 100 WHERE id = {to}")?
    tx.commit()
}
```

Without the `errdefer`, this is E0173 at the first `?` after `begin`; without the last line, at the end of the function.

- **Handing on.** A plain parameter, `self: Tx` or `tx: Tx`, takes the value for good: after `tx.commit()` there is no `tx`, and a use of it is E0174. So is finishing one from outside a loop in the loop's body, unless the loop is left at once. A value is handed on too by being a function's result, or a part of one (`Ok(tx)`, `(tx, n)`), and by being given to a variable, a field of another `@must_finish` type, or the closure of `map`, `flat_map` or `map_error`.
- **Lending.** A `mut` parameter, `mut self` or `mut tx: Tx`, lends the value: the caller still has it, so the function cannot finish it (E0174). Reading a field lends it too, and so does a method promoted from an embedded struct, as `tx.exec` above, which is `tx.Db.exec`.
- **The end of it.** A value ends by being taken apart, `let Tx { .. } = self` or a `match` on an enum. Only code in the file that declares the type may do that (E0175 elsewhere), so its methods say what finishing means. A part that must itself be finished has to be named in the pattern.
- **Every way out counts** (E0173): the end of the block that holds the value, `return`, `break`, `continue`, and a `?` after it. Where two branches meet, both or neither must have finished it. A `_`, a statement or a `let _` that drops a value, and a variable given a new value while it holds an unfinished one, lose it. A `panic` in the program is not a way out to write code for, but one without a cleanup leaves the value unfinished.
- **Cleanups.** `errdefer tx.rollback()` covers every way out after it on which the function fails, panics and cancellation included; `defer tx.rollback()` covers every way out, for work to undo unless it was committed. Such a cleanup runs only while the value is unfinished, so neither rolls back after a `tx.commit()`, whatever that returns. While a call's arguments are worked out the value is not finished yet. A cleanup finishes one value, and a value has one cleanup in reach; one that uses a value must finish it (E0174).
- **Where a value can be** (E0177 elsewhere): a variable, a parameter, a result, an `Option`, a `Result`, a tuple, and a field of another `@must_finish` type. So it is in no list, map, channel, `Shared`, `dyn` value or task's result, in no struct or enum that need not be finished, and no generic function or type takes one, except the `Option` and `Result` methods above, `ok()`, `is_some()`, `is_none()`, `is_ok()`, `is_err()` and `??`. A closure cannot use one from outside it, since it could run twice or never; it can take one as a parameter, or make its own. `==`, `@derive` and a method as a function value (`tx.commit` without a call) are not for one, and a generator has none unfinished at a `yield`.

### Type aliases

`type Name = Type` gives a type another name. It is the same type, not a new one: a value of either is a value of both, and messages show the type it stands for.

```
type Counts = Map[Str, Int]
type Pair[T] = (T, T)
type Handler = fn(Request) -> Response
pub type Parsed[T] = Result[T, Str]

fn swap[T](p: Pair[T]) -> Pair[T] {
    (p.1, p.0)
}
```

- An alias can take type parameters, and must be given exactly that many (E0109). `pub type` exports it; other modules write `shapes.Path`. Its body is read as its own file reads it, so a package can export another of its files' types under its own name: `pub type Ctx = web.Ctx`.
- It cannot contain itself, directly or through other aliases (E0116): `type Tree = List[Tree]` would never end; declare an enum for that.
- It cannot reuse the name of another type or item in its module, or of a built-in type (E0106).
- A method declared on an alias is a method on the type it stands for: `fn total(self: Counts)` is a method on `Map[Str, Int]`, private to its file like any method on a built-in type. A union, `type LoadError = IoError | ParseError`, cannot have methods (below).

### Refined types

`type Name = Base where range` declares a new type: the values of `Base` within `range`. Unlike an alias, it is a type of its own.

```
type Port = Int where 1..=65535
type Replicas = Int where 0..
type Percent = UInt8 where ..=100
type Label = Str where len 1..=63
type Tag = Str where matches "v[0-9]+"
type Name = Str where len 1..=63, matches `[a-z0-9]([-a-z0-9]*[a-z0-9])?`
```

- The base is `Int`, a fixed-size integer type (`Int8` ... `UInt64`), or `Str`. An integer type is refined by its value, and `Str` by its length, written `len` (counted in bytes, as `len()` counts them), by a pattern, written `matches` and a string on one line without interpolation (raw or not), or by both, the length first: `len 1..=63, matches "..."`. A pattern is a regular expression of the `regex` module (section 19), and a string is one of the type's when the pattern matches it whole, as `r.matches(s)` says: `matches "v[0-9]+"` holds `"v12"` and not `"v12x"`. Anything else is E0141: another base, type parameters, `len` or `matches` on an integer type, neither on `Str`, or a pattern `regex.compile` refuses, with its message ("`[a-` is not a pattern: regex: missing `]` at byte 0").
- The range is `lo..=hi` (both ends included), `lo..<hi` (`hi` left out), `lo..` or `..=hi` and `..<hi` (open at one end); `..` with no end is a parse error (E0003). It must hold at least one value, and sit within the base type (`UInt8 where 0..=300` is E0141). `..=` is written only here.
- **Literals are checked where they are written.** An integer literal, a negated one, or for `len` a plain string literal, given where a refined type is expected (a `let` with that type, an argument, a field, a function's result, an item of a `List` or array literal, a `match` arm's value, or inside any of these where the type expected holds the refined one: `Some(80)` as an `Option[Port]`, `Ok(443)` as a `Result[Port, E]`, `(80, "web")` as a `(Port, Str)`) must be in range, or it is E0140: "0 is not a `Port`, which holds 1 to 65535". A string literal is checked against a pattern as well, once its length is in range: "\"Web\" is not a `Name`, which matches `[a-z0-9]...`".
- **Any other value is checked when the program runs**, by `Port.from(v)`, which takes a value of the base type and returns `Result[Port, Str]`: `Port.from(70000)` is `Err("expected a whole number from 1 to 65535, found 70000")`, and `Tag.from("x")` is `Err("expected a string that matches `v[0-9]+`")` (the string itself is left out, as it may be a secret). Handle it with `?`, `??` or `match` as any `Result`; a failed check is never a panic. A value of the base type where a `Port` is expected is E0201, with a note that says to check it with `Port.from(v)`. Another module writes `net.Port.from(v)`. `from` is the only function on the type itself (E0108 for others). Without the call it is a value, a `fn(Int) -> Result[Port, Str]` to pass on: `p.int_as("port", Port.from)` (section 19, flags), `texts.map(Label.from)`.
- **A refined value is a value of its base** at the top level: a `Port` can be passed, returned or bound where an `Int` is expected, compared with an `Int`, printed, and its base type's methods called on it. Arithmetic on it gives the base, so `p + 1` is an `Int`, and the checker does not narrow a value after an `if`: to get a `Port` back, check it with `Port.from`. An `Option[Port]` goes where an `Option[Int]` is expected in the same way. Inside any other container it is not widened: a `List[Port]` is not a `List[Int]` (E0201); map it to change it. A `mut` argument has exactly its parameter's type, so neither goes to a `mut n: Int` or a `mut n: Option[Int]`.
- `json`, `yaml` and `toml` (section 19) check a refined value as they decode it, at any depth: a field, a list's item, an `Option`. A value out of range fails the decode with the same message, naming its place ("`port`: expected a whole number from 1 to 65535, found 0", "`ports[1]`: ..."). Encoding writes the base value. `sql` binds it as its base and checks it as it reads a row.
- At run time a refined value is its base value: it costs nothing to carry. In patterns, a refined value matches the base's literals (`match p { 22 => ..., _ => ... }`).
- `pub type` exports it, like an alias.
- **Methods.** `fn privileged(self: Port) -> Bool` is a method of `Port`, as on a struct: declared in the type's module, `pub` to call it from another (E0402 otherwise). A refined value has its base's methods too, so a method cannot take one of their names (E0106: "`Port` already has a method `abs`, from its base `Int`"). A method of the base is not one of the refined type's: inside it, `self + 1` is an `Int`, and `Port.from` makes a `Port` again.
- **Shape.** A struct or enum holding a refined value can `@derive(shape)` (section 19, `shape`): the refined value is described by its name, its base and its limits (`shape.Refined`), taken apart as its base's value, and checked as it is built, so a value out of range does not fit ("shape: `port`: expected a whole number from 1 to 65535, found 0"). `shape.of()` gives the shape of a refined type itself as well.

### Distinct types

`type Name = distinct Base` declares a new type that holds what `Base` holds and does not mix with it, nor with any other type made from it.

```
type UserId = distinct Int
type OrderId = distinct Int
type Email = distinct Str
type Meters = distinct Float
type Seat = distinct Int where 1..=400
```

- The base is a number type (`Int`, a fixed-size integer, `Float`, `Float32`), `Str`, `Bool` or `Bytes`. Any other, a number with a unit, a refined type, another distinct type and type parameters are E0141: a `struct` is a type of its own already. `distinct` is a word only right after the `=` of a `type`.
- **`UserId.from(v)`** makes a `UserId` of an `Int`, and **`id.value()`** gives the `Int` back. Neither can fail, and nothing else converts: an `Int` or an `OrderId` where a `UserId` is expected, and a `UserId` where an `Int` is, are E0201. This is what sets a distinct type apart from a refined one, which goes wherever its base does. `from` is the only function on the type itself (E0108 for others), and a value without the call, `ids.map(UserId.from)`.
- **A literal is one where a distinct type is expected**, in the places a refined type takes one (above): `find_user(7)`, `id == 0`, `let at: Meters = 2.5`, `let ids: List[UserId] = [1, 2]`. So is a literal in a pattern: `match id { 0 => ..., _ => ... }`.
- **With a `where`**, `distinct Int where 1..=400`, it holds only those values, written and checked as a refined type's: `Seat.from(v)` is a `Result[Seat, Str]`, and a literal out of range is E0140. Its base is then one a refined type can have.
- **What works on it directly:** `==` and `<` with another of the same type, `sort()`, `min()` and `max()`, a map's key where the base can be one, printing and interpolation (as its base's), and a tagged string's value, where it goes in as its base. Arithmetic and the base's methods do not (`id + 1`, `email.len()`): take the `value()`.
- **Methods.** `fn guest(self: UserId) -> Bool` is a method of `UserId`, by the rules of a refined type's, but may have the name of a base's method, since it has none of them; `value` is taken (E0106). The methods `add`, `sub`, `neg`, `eq` and the others of section 5 give it operators, as they do a struct: with `fn add(self: Meters, other: Meters) -> Meters`, `a + b` is a `Meters`. Its methods do not satisfy an interface's (E0111): for that, hold the value in a `struct`.
- `json`, `yaml`, `toml` and `sql` read and write it as its base (a map's key in JSON is still a `Str` itself). `@derive(default)` has no default for it. `@derive(shape)` describes it as a `shape.Refined` with its name and its base, with no limits when it has none.
- At run time it is its base value: it costs nothing to carry. The checks against mixing are all made as the program is checked.

### Bits types

`bits Name: Base { ... }` declares a type that is an integer whose bits have names: a device's register, a word of a packet's header, a set of flags.

```
enum WordLength { Five, Six, Seven, Eight }

bits LineControl: UInt32 {
    send_break: Bool at 0,
    parity: Bool at 1,
    two_stop_bits: Bool at 3,
    fifo: Bool at 4,
    word: WordLength at 5..=6,
}

let mut line = LineControl.from_bits(0x80)
line.fifo = true
line.word = Eight
line.to_bits()                              // 0xf0: bit 7, which has no name, is kept
```

- The base is `UInt8`, `UInt16`, `UInt32` or `UInt64`. Each field says which bits it is, `at 4` or `at 5..=6`, both ends included, bit 0 the lowest. Two fields cannot share a bit, a field cannot go past the base, and the type names at least one (E0166). The order of the fields means nothing to the layout. It has no type parameters.
- A field is one of these, and anything else is E0166:
  - a `Bool`, one bit;
  - a `UInt8`, `UInt16`, `UInt32` or `UInt64`, of at most as many bits as that type has;
  - an `Int8`, `Int16` or `Int32`, of 2 bits at least, the highest of them the sign, so that 4 bits hold -8 to 7;
  - an enum without type parameters, of 1 to 8 bits. A variant's number is its place in the enum, counted from 0, or the `@value(n)` after it, and no two have the same. Every number the bits can hold must have a variant, since any may be read. A last variant that holds a `UInt8`, `Reserved(UInt8)`, takes the numbers no other has, with the number in it; it is the only one that may hold a value.
- **It is used as a struct is.** Fields are read, assigned and matched by name, `{ line with parity: true }` changes a copy, and a literal names every field (E0206): `LineControl { send_break: false, ... }`. Assigning a field and `with` keep every other bit, those without a name included, and a literal has 0 in them. A field cannot be passed as `mut` (E0209).
- **A number that does not fit** its field is E0167 where it is written as a literal, in a pattern too, and a panic otherwise: `18 does not fit in level, which has 3 bits`. A `Reserved(n)` stores `n`, so one whose number has a variant of its own reads back as that variant.
- `Name.from_bits(n)` is the value whose integer is `n`, any `n`, and `x.to_bits()` the integer. There is no other way between them: a `LineControl` is not a `UInt32`, nor another `bits` type (E0201). `Name.from_bits` can be passed on as a `fn(UInt32) -> Name`.
- `==`, `<` and map keys take the whole integer, the bits without a name included. In an interpolation it is written as a struct with its fields, `LineControl { send_break: false, ... }`.
- `json`, `yaml`, `toml`, `sql` (section 19) write and read its integer; one that is not a value of the base fails the decode. It comes with its `@encode` and `@decode`, so it cannot have others (E0129).
- It can have methods, as a struct can, but none named as one it comes with (E0106). `@derive(eq, ord, hash, show, default)` go on it, and its default is all zeros; `@derive(shape)` does not (E0132).
- `pub bits` exports the type with its fields, which have no `pub` of their own. A field may be `@deprecated`.
- At run time it is its integer: reading a field is a shift and a mask, and assigning several in a row is one `&` and one `|`.

**Flag sets.** When every field is a `Bool`, the type is also a set of flags:

```
bits TcpFlags: UInt8 {
    fin: Bool at 0,
    syn: Bool at 1,
    rst: Bool at 2,
    ack: Bool at 4,
}

let f = TcpFlags.syn | TcpFlags.ack
f.contains(TcpFlags.syn)                    // true
f.ack                                       // true
(f - TcpFlags.syn).to_bits()                // 16
```

- `Name.field` is the value with that bit alone. `a | b` has the bits of both, `a & b` those in both, `a ^ b` those in one, and `a - b` those of `a` that are not in `b`; both sides are the same type. `a.contains(b)` says whether every bit of `b` is in `a`, and `a.is_empty()` whether it has none. The empty set is `Name.from_bits(0)`.
- On a `bits` type with any other field these are compile errors: E0108 for `Name.field`, E0201 for the operators.

### Devices

**Experimental**: what this part describes is outside the promise of section 20 and may change in any release.

A microcontroller's devices are controlled through registers, which are words at fixed addresses. `device` declares a kind of device, with a place for each register, and `chip` says which devices a chip has and where:

```
bits State: UInt32 { tx_full: Bool at 0, rx_full: Bool at 1 }

device Uart {
    data: UInt32 at 0x00,
    state: read State at 0x04,
}

chip Mps2 {
    uart0: Uart at 0x5020_0000,
}

fn put(u: Uart, b: UInt8) {
    while u.state.read().tx_full {}
    u.data.write(b.to_uint32())
}

fn main(root: Root) {
    put(root.chip.uart0, 65)
}
```

- **A device is a capability.** `root.chip` holds the devices of the chip the program declares, and nothing else gives one: a device has no literal, and an address cannot be turned into one. `put` can reach that one UART and nothing else, and `limen caps` shows it as `Mmio (via Uart.data.at)`. A device is passed around as its address, so it costs nothing, and a read or a write compiles to one load or store.
- **A register** holds a `UInt8`, `UInt16` or `UInt32`, or a `bits` type of one. `at` is its distance from the device's start, a multiple of its size. After the `:`, `read` says the hardware only lets it be read and `write` that it is only written. Its methods come from the `mmio` module (section 19), without a `use`: `read()`, `write(v)`, and `update(f)`, which reads, calls `f` and writes. Each call reaches the hardware exactly once, in the order written; none is dropped or joined with another.
- **Several alike:** `channels: Array[Channel, 16] at 0x000 step 0x40` is 16 devices, one every `0x40` bytes; without `step` one follows the other, which registers may do and devices may not. `d.channels[i]` checks `i` as any array does.
- **A register that holds an address** is declared `Addr`: `write_addr: Addr at 0x04`. The hardware writes to memory wherever such a register says, past every check the language makes, so writing one takes a `Foreign` that allows `mmio`, and an `Addr` comes only from a register (`u.data.addr()`) or from a transfer's bytes (`mmio.fill` and `mmio.drain`, section 19). Once an address is written, how far the hardware goes is up to the rest of the device, such as a count beside it, so a device that moves memory belongs to its driver alone: hand out functions that take and return `Bytes`, not the device.
- **Two registers** cannot overlap, except that one that is only read and one that is only written may share a place, as hardware has it. This and every other mistake in a declaration is E0170.
- A device's fields are `pub` with it (`pub device Uart`) and have no `pub` of their own. It takes no type parameters and no `@derive`. Devices cannot be compared or printed, and a program has one chip where it uses `root.chip` (E0103).
- **On a computer** there is no chip: `root.chip` in a program built for one is E0169, and the rest of the program is checked and tested as usual. A test takes a device of its own, whose registers are kept in memory (section 12):

```
test "waits, then writes" (u: virtual Uart) {
    u.state.feed([State.from_bits(1), State.from_bits(0)])
    put(u, 65)
    assert_eq(u.data.writes(), [65])
}
```

- `limen gen CHIP.svd` writes these declarations from the file a chip's maker describes it in (section 17, Tools).
- **The addresses are trusted.** A wrong one reaches another device, or none, which stops the program. So the declarations of a dependency count as C does: it needs a line in `[trust] foreign` to declare a device or a chip (E0320, section 18).

### Interrupts

A device calls for the processor's attention with an interrupt. A `chip` names the ones the program uses, each `at` its number in the chip's datasheet, and `root.chip` gives them as it gives devices: capabilities, of the type `mmio.Interrupt`.

```
chip Rp2350 {
    uart0: Uart at 0x4007_0000,
    uart0_irq: Interrupt at 33,
}

fn receive(u: Uart, irq: mmio.Interrupt) -> UInt32 {
    while u.state.read().empty { irq.wait() }
    u.data.read()
}
```

- **`irq.wait()`** lets the other tasks run until the interrupt comes, and the processor sleeps when none has anything to do. It is off again before `wait` returns, so that the device can be served without hurry, and on at the next `wait`. An interrupt that came before the call counts, once however often it came, so `wait` may return with nothing new to see: ask the device, in a loop, as above. One task at a time can wait for an interrupt.
- **`irq.handle(|| { ... })`** is for a device that cannot wait for a task to have its turn. The function runs each time the interrupt comes, at once, in the middle of whatever a task is doing. `irq.off()` ends it.

```
irq.handle(|| {
    while !u.state.read().empty {
        select {
            bytes.send(u.data.read()) => {},
            _ => { let _ = lost.add(1) },
        }
    }
})
while let Some(b) = bytes.recv() { ... }
```

- **What a handler can do.** Since a task may be taking memory just then, a handler takes none, and since every task stands still, it waits for nothing. It uses registers, numbers, enums and structs of these, `Atomic`s, and channels, in a `select` with a `_`; what it cannot use is E0171: a `Str`, a list, `root.stdout`, a task, `irq.wait()`. The compiler looks through all the functions a handler calls, so what it calls must be known: the function is written in the call, or is one the program names, and one it was given as a value is refused. This is checked in every program, for a computer too.
- A panic in a handler ends the program, also under a `catch` in the task it interrupts, and so does a stack deeper than 4 KB. One handler does not interrupt another.
- **`irq.raise()`** has the interrupt come, as the device would. A test takes an interrupt of its own, on a computer too, and raises it:

```
test "takes what comes" (u: virtual Uart, irq: virtual mmio.Interrupt) {
    let bytes = listen(u, irq)
    u.state.feed([State.from_bits(0), State.from_bits(16)])
    u.data.feed([65])
    irq.raise()
    assert_eq(bytes.recv(), Some(65.to_uint32()))
}
```

- Two fields of a chip cannot have one number, and a number the board has not is an error when the program is built for it (E0170).

### Structs made from another

`type Name = Struct without field, ...`, `type Name = Struct only field, ...` and `type Name = optional Struct` declare a struct whose fields come from another's. When the other gains a field, or a field's type changes, so does the one made from it.

```
@derive(shape)
pub struct Todo {
    pub id: Int,
    pub title: Str @key("name"),
    pub note: Option[Str],
}

pub type NewTodo = Todo without id              // title and note
pub type TodoLine = Todo only id, title         // those two, in this order
pub type TodoPatch = optional Todo without id   // title: Option[Str], note: Option[Option[Str]]
```

- It is a struct of its own, as if its fields were written out: `NewTodo { title: "milk", note: None }` builds one, it has methods of its own and none of `Todo`'s, and neither goes where the other is expected (E0201). Each field keeps its type, its `@key` and its tags, and is `pub` where the other's is. It has the other's `@derive`, with what its own `@derive` adds; `@must_finish` and `@tag` cannot stand on it (E0126).
- **`optional`** makes each field an `Option` of its type, also one that is an `Option` already: `note` above is an `Option[Option[Str]]`, which is `None` when it was left out and `Some(None)` when it is to be emptied. An embedded struct becomes a plain field.
- What it is made from is a struct with fields of its own or one made this way, of this module or another's, with its type arguments if it is generic (`type Slice[T] = Page[T] without total`; E0109). Anything else is E0145: an enum, a number, a tuple, a `bits` type, a device, a C struct, an effect or a `@must_finish` struct. One made from itself is E0116. A name that is not one of its fields is E0103, one written twice E0106.
- **Other modules.** A struct with fields private to its module can be used in another only with `only` and the names of public ones (E0402); so can one that may gain fields (`..`, E0406), as the type made of it would gain them too. Its own module can use all of them.
- `without`, `only` and `optional` are words only here, in a `type`.

**Filling in the rest.** `..value` at the end of a struct literal gives the fields that are not written, each from the field of the same name of `value`, a struct of any type:

```
let todo = Todo { id: 7, ..new }       // a NewTodo's title and note
let line = TodoLine { ..todo }         // what TodoLine has of it
```

- A field that neither the literal nor `value` has is E0206, and one of `value` whose type does not fit is E0201. What `value` has beyond that is not used. `value` is computed once, before the written fields. A literal that writes every field has no use for a `..` (E0206).

**Applying a patch.** `..patch` at the end of a copy changes the fields that are `Some` in `patch`, a struct whose every field is an `Option` of the one it changes:

```
let changed = { todo with ..patch }              // keeps what `patch` leaves as None
let done = { todo with title: "tea", ..patch }   // `title` is "tea", whatever `patch` says
```

- The struct copied is computed first, then `patch`, then the written fields. A field of `patch` that the copy does not have is E0103, and one that is not an `Option` of its type is E0201. With `json`, `yaml` and `api` (section 19) a `TodoPatch` is the body of a PATCH: a field left out is `None`, and stays as it is; a null is `Some(None)`, and empties `note`, while for `title`, which cannot be empty, it is `None`.

### Units of measure

A number type can say what it counts: `Int[ms]` is a count of milliseconds and `Float[MB/s]` a rate. Mixing two units is a compile error. A unit is only in the type: the value is the plain number, so units cost nothing when the program runs.

```
unit mcpu
unit cpu = 1000 mcpu

struct Limits { cpu: Int[mcpu], memory: Int[MiB], timeout: Int[ms] }

fn rate(size: Int[B], took: Int[s]) -> Int[B/s] {
    size / took
}

let l = Limits { cpu: 2cpu, memory: 512MiB, timeout: 30s }
let left = l.timeout - 250ms        // Int[ms]
let wrong = l.timeout + l.memory    // E0201: `ms` and `MiB`
```

- **Types.** `Int`, `Int8` to `UInt64`, `Float` and `Float32` take a unit in brackets: one name, or names combined with `*`, `/` and `^`, as in `Int[ms^2]`, `Float[MB/s]` or `Int[1/s]`. `/` divides by the one name after it, so joules per kilogram and kelvin is `J/kg/K`; there are no parentheses. The order is not part of the type, and a power is 1 to 99. A unit that cancels out (`Int[s/s]`) is E0164.
- **Built in** are `ns`, `us`, `ms`, `s`, `min`, `h` and `d` for time, and `B`, `KiB`, `MiB`, `GiB`, `TiB` (by 1024) and `kB`, `MB`, `GB`, `TB` (by 1000) for sizes.
- **Declarations.** `unit mcpu` declares a unit of its own. `unit cpu = 1000 mcpu` declares one that is a whole number of another, so the two convert. `unit m = kube.mcpu` is another name for the same unit. `pub unit` exports one, and other modules write `kube.mcpu`. A declaration that is counted in itself, is less than 1, does not fit an `Int`, or has the name of a built-in unit is E0165; an unknown unit is E0164. Units have names of their own: a variable called `ms` or a function called `min` does not clash.
- **Literals.** `5ms` is an `Int[ms]` and `1.5s` a `Float[s]`. A literal with a unit is accepted where another unit of the same kind is wanted when the number is exact there: `5s` as an `Int[ms]` is `5000`, and `1500ms` as an `Int[s]` is an error. Between two literals the finer unit wins: `1s + 500ms` is an `Int[ms]`. A bare number is never taken for one with a unit; the fix is `5000ms`.
- **Operators.** `+`, `-`, `%`, `==`, `<` and the others that compare need the same unit on both sides, and `+`, `-` and `%` keep it. `*` and `/` combine units: `100MiB / 4s` is an `Int[MiB/s]`, and `t / 1s` a plain number once the units cancel out. A plain number scales one: `t * 3`. The bitwise operators and shifts take plain numbers only.
- **Nothing converts by itself**, neither between units nor to and from a plain number:

| Method | Gives |
|---|---|
| `n.with_unit(ms)` | the plain number `n` as a count of that unit |
| `d.to(s)` | the same amount in another unit of its kind; an integer rounds toward zero, and a result too large for the type panics, as `*` does |
| `d.value()` | the plain number |

The built-in capabilities and the standard library use units for times: a moment (`clock.now_ms()`) and a duration (`clock.sleep(5s)`) are `Int[ms]`, or `Int[ns]` or `Int[s]` where the name says so. A name such as `idle_ms` says which unit it is kept in, not which one you write: `idle_ms: 1min`.

`with_unit` and `to` take a unit, not a value: `d.to(MB/s)`, `n.with_unit(kube.mcpu)`. `to` between kinds (`d.to(MiB)` on a time) is an error.

- **Everything else keeps the unit.** `abs`, `min`, `max`, `xs.sum()`, `xs.sort()` and generic code give the unit back: `[5ms, 1s].max()` is an `Option[Int[ms]]`. A number with a unit prints, formats and encodes (JSON, YAML, TOML, SQL) as the plain number, and decodes from one; `@derive(shape)` describes it as its number type, and an `@export` passes it to JavaScript as a number.
- A pattern has no units: match on `d.value()`, or use a guard.

### Methods

A function whose first parameter is named `self` is a method of that parameter's type, and is called with a dot:

```
struct Point {
    x: Float,
    y: Float,
}

fn add(self: Point, o: Point) -> Point {
    Point { x: self.x + o.x, y: self.y + o.y }
}

fn swap[A, B](self: Pair[A, B]) -> Pair[B, A] {
    Pair { first: self.second, second: self.first }
}

let p = a.add(b).add(c)
```

- `self` must be the first parameter, and its type a struct or enum declared in the program, generic or not, or one of the built-in types below (E0110).
- A file can add methods to `Int`, `Float`, `Bool`, `Str`, `Bytes`, `List[T]`, `Map[K, V]`, `Option[T]`, `Result[T, E]` and `IoError`: `fn shout(self: Str) -> Str { self.to_upper() + "!" }` makes `"hi".shout()` work **in that file only**. Built-in types belong to no module, so this keeps two modules' helpers from clashing; such a method cannot be `pub` (E0110), and it cannot reuse the name of a built-in method (E0106), except one newer than the file's edition, which the file's own method hides, with warning W0006 (section 20). Export a plain function to share it. Methods added this way do not count toward interfaces, and capabilities, channels and arrays cannot get methods.
- A method named for an operator, `add`, `sub`, `mul`, `div`, `rem`, `neg`, `eq` or `lt`, is also called by that operator when it has the operator's shape and is pure: `p + q` is `p.add(q)` (section 5).
- A method is only called with a dot: `p.add(q)`, never `add(p, q)`. Its name does not clash with a plain function or with methods of other types, so `fn area(self: Circle)` and `fn area(self: Rect)` can both exist.
- Methods take `self` by value like any parameter; to "change" a value, return the new one, or declare it `mut self`. `fn add(mut self: Buf, x: Int) { self.items.push(x) }` changes the value it is called on, which must be a `mut` place, as for `push`: `buf.add(1)`, with no marker on the receiver. The receiver counts as a `mut` argument of the call (E0214). Such a method satisfies an interface method declared `mut self`, and no other: the `mut` markers of a method and of the interface's method must be the same, `self` included (E0111, Interfaces below).
- A method without the call is a value: `p.add` is a function that calls `add` on `p`, the same as `|q| p.add(q)`. Like a closure, it holds a copy of `p` taken when `p.add` is evaluated, so `[a, b].map(origin.add)` works and later changes to `p` do not reach it. This works for every method that can be called with a dot: user methods, `dyn` and interface-bounded methods, and built-in ones (`let say = out.print`), except `push`, `truncate`, `pop`, `remove` and methods declared `mut self`, which change their receiver (E0215). A method whose other parameters are `mut` is a value of a type that marks them: for `fn count(self: Buf, mut n: Int) -> Int`, `b.count` has type `fn(mut Int) -> Int`. (It is `p.add`, as in Go and Swift, and not `Point.add`: the value already knows its type, and `Name.x` is taken by enum variants and modules.)
- In a module, only `pub fn` methods can be called from other modules (E0402).

### Interfaces

An interface lists methods. Any type that has them satisfies it; there is no declaration that it does. Interfaces are used as bounds on a function's type parameters:

```
interface Shape {
    fn area(self) -> Float
    fn name(self) -> Str
}

fn total[T: Shape](xs: List[T]) -> Float {
    xs.map(|s| s.area()).fold(0.0, |a, b| a + b)
}

total([Circle { r: 1.0 }, Circle { r: 2.0 }])   // Circle has `area` and `name`
```

- Inside the function, a value of type `T` has exactly the methods its bounds declare. Several bounds are joined with `+`: `[T: Shape + Named]`.
- An interface method can have a body, its **default**: a method written once over the others, which a type that has the other methods gets without writing it, and which a type may still write for itself.

```limen
interface Shape {
    fn area(self) -> Float
    fn name(self) -> Str
    fn describe(self) -> Str {
        "{self.name()} of area {self.area()}"
    }
}
```

  A type satisfies `Shape` with `area` and `name`; its own `describe`, if it has one, is used instead of the default, and must have the declared type as any method must (E0111). The body is checked once, as a generic function over a `Self` bounded by the interface: `self` has the interface's methods and nothing else, so it calls the others, the default methods included, and a `mut self` default changes its receiver through `mut self` methods. A default is reached through the interface, in a function bounded by it (`fn show[T: Shape](s: T)`, `s.describe()`) or on a `dyn Shape` value; on a value of the type itself, `circle.describe()` names only the type's own methods (E0105), since nothing in the type says that it is a `Shape`. Code is still generated for each type used, so a default costs what a method of the type's own does.
- At each call the compiler checks that the type used for `T` has every method with the same parameter and result types (E0111). Built-in types count with their built-in methods, so `Clock` satisfies `interface Ticker { fn now_ms(self) -> Int[ms] }`.
- An interface method's parameters can be `mut`, `self` included, and a method satisfies it only with the same markers (E0111, with a note naming the parameter):

```
interface Sink {
    fn write(mut self, s: Str)
    fn count(self, mut n: Int) -> Int
}

fn fill[T: Sink](mut t: T) {
    t.write("x")
    let mut k = 0
    let n = t.count(mut k)
}
```

  `fn write(mut self: Buf, s: Str)` satisfies `write`, and a `write` that takes `self` does not; `fn count(self: Buf, n: Int) -> Int` does not satisfy `count`. Built-in methods count as taking `self`, so `push`, `truncate`, `pop` and `remove` satisfy no interface method. Calling a `mut self` method on a bounded value changes that value, which must be a `mut` place (E0205), as for a struct's method: `fill` takes `mut t: T`. A `mut` argument is passed as to any method (section 4).
- Two bounds are built in and have no methods. `Ordered`: the type has `<` (section 5), so `fn lowest[T: Ordered](xs: List[T])` can compare items and call `xs.min()` or `xs.sort()`. `Key`: the type can be a map key (`Int`, `Str`, `Bytes`, `Bool`, and tuples, structs and enums of them), so `fn index[K: Key, V](xs: List[V], key: fn(V) -> K) -> Map[K, V]` can build a map keyed by `K`; keys are ordered too, so `Key` includes `Ordered`. A type that is not ordered or not a key is E0111 at the call. They cannot be `dyn`, and no interface can take their names.
- Code is generated separately for each type used, so a call through an interface costs the same as a direct call.
- An interface is not a type: `fn f(s: Shape)` is E0102; write `fn f[T: Shape](s: T)`. A list holds one type, so `List[T]` cannot mix `Circle` and `Square` values.
- Bounds go on the type parameters of functions, structs and enums (below), not of interfaces or aliases.
- Because built-in capabilities satisfy interfaces too, tests can pass a fake:

```
interface Ticker {
    fn now_ms(self) -> Int[ms]
}

struct FakeClock {
    t: Int[ms],
}

fn now_ms(self: FakeClock) -> Int[ms] {
    self.t
}

fn elapsed[C: Ticker](c: C, since: Int[ms]) -> Int[ms] {
    c.now_ms() - since
}

test "elapsed" {
    assert_eq(elapsed(FakeClock { t: 1500ms }, 1s), 500ms)
}
// in main: elapsed(root.clock, start)
```

`limen caps` reports a function with bounded type parameters like one that takes callbacks: what it can do depends on the type it is called with.

#### Generic interfaces

An interface can take type parameters, used in its methods. A bound names its arguments:

```
interface Container[T] {
    fn get(self, i: Int) -> Option[T]
    fn len(self) -> Int
}

fn count[C: Container[Int]](c: C) -> Int {
    c.len()
}

fn first[C: Container[T], T](c: C) -> Option[T] {
    c.get(0)
}

first(["a", "b"])     // Some("a"): `List[Str]` has `get` and `len`, so T is Str
count([1, 2, 3])      // 3
```

- An argument can be a type parameter of the function, as `T` in `first`. At each call it is inferred from the methods of the type used, here `List[Str]`'s `get`, so `first(xs)` has type `Option[Str]`. Inside, `c.get(0)` has type `Option[T]`.
- A generic interface is always written with its arguments: `[C: Container]` or `Container[Int, Str]` is E0109, with the right form in the note. A type that has the methods with other types, such as a `get` returning `Option[Str]` for `Container[Int]`, is E0111.
- Interfaces from other modules and aliases work as anywhere else: `[C: coll.Container[Int]]`, and `type Ints = Container[Int]` makes `[C: Ints]` the same bound.
- There are no associated types: a type an interface's methods depend on is a parameter of the interface, inferred as above. `fn first[C: Container[T], T](c: C) -> Option[T]` says what an associated `Item` type would, with nothing new to learn.

#### Bounds on structs and enums

A struct's or enum's type parameters can have bounds, written as on functions:

```
struct Sorted[T: Ordered] {
    items: List[T],
}

enum Tree[K: Key, V] {
    Leaf,
    Node(K, V, Tree[K, V], Tree[K, V]),
}

fn insert[T](self: Sorted[T], x: T) -> Sorted[T] {
    let mut items = self.items
    items.push(x)
    Sorted { items: items.sort() }
}
```

- Every place the type gets its arguments is checked against the bounds (E0111): a struct literal, a variant, and every type written with it, such as `let s: Sorted[Foo]`, a parameter, a field or a result type.
- A function whose parameter has the type with a type parameter as an argument gets the bounds for free: in `insert`, `T` is `Ordered` because `self` is a `Sorted[T]`, so `items.sort()` (and `<` on two `T`s) works without writing `[T: Ordered]`. That holds only for parameters; a function that makes a `Sorted[T]` from a plain `T`, or returns one, declares the bound itself, and so does a struct with a `Sorted[T]` field.

### Interface values: `dyn`

`dyn Shape` is a type: a value of any type that satisfies `Shape`, called through the interface's methods. A list of them can mix types:

```
let shapes: List[dyn Shape] = [Circle { r: 1.0 }, Square { s: 2.0 }]
for s in shapes {
    out.print("{s.name()}: {s.area()}")
}
```

- A struct or enum value becomes `dyn Shape` where one is expected: an annotated `let`, a function argument, a list literal of that type, a struct field, a `return`, the last expression of a function returning `dyn Shape`, `push`, or the argument of a constructor whose type is expected, as `Some(x)` where an `Option[dyn Shape]` is expected and `Err(x)` in a function returning `Result[T, dyn Error]`. The expected type reaches into each branch of an `if`, a `match` and a block, so the branches can hold different types. Its type must satisfy the interface (E0111).
- Only struct and enum values can become `dyn`, and only if they hold no capability, function or channel (E0112), directly or through the fields of the structs and enums inside them, so a `dyn` value never hides authority. To work with such values through an interface, use a bounded type parameter instead. The one exception is `dyn Error` (below), which `Str` and `IoError` values can become too.
- Only the interface's methods can be called on a `dyn` value. It prints like the value inside. `==` is not allowed.
- To choose between types, say where the `dyn` is expected: `let s: dyn Shape = if big { Circle { r: 1.0 } } else { Square { s: 2.0 } }`. Without an expected type, the branches of an `if` must have the same type.
- A `dyn` value is boxed and its calls go through a table of methods; a bounded type parameter (`[T: Shape]`) has no such cost.
- A `mut self` method of the interface changes the `dyn` value it is called on, which must be a `mut` place: `let mut d: dyn Sink = Buf { items: [] }` and then `d.write("x")`, or a parameter `mut d: dyn Sink`. A `dyn` value is copied on write, like a list: one that shares its box with another value is copied before the call, so the other keeps what it held, and one held once is changed in place.
- A generic interface is `dyn` with its arguments: `let bags: List[dyn Container[Str]] = [a, b]`. `dyn Container[Int]` and `dyn Container[Str]` are different types.

### Effects

An effect is something a function asks of whoever called it, however far up, and a `handle` answers it. A tool that deletes files asks before each one, without knowing whether a person, a test or a rule answers:

```
effect Confirm {
    fn ask(self, what: Str) -> Bool
}

fn clean(ok: Confirm, dir: Fs, names: List[Str]) -> Result[Int, IoError] {
    let mut gone = 0
    for n in names {
        if ok.ask(n) {
            dir.remove(n)?
            gone = gone + 1
        }
    }
    Ok(gone)
}

let gone = handle ok: Confirm {
    ask(what) => what.ends_with(".tmp"),
} in clean(ok, dir, names)
```

- **`effect`** declares operations, written as an interface's methods with `self`, no `mut` and no body. It can be generic (`effect State[T]`) and `pub`. A function that asks takes the effect as a parameter, so its signature says so, as it says which capabilities it uses, and `limen caps` lists it: `clean  Fs + asks Confirm`. An operation that returns a capability is listed as the way to it, `Fs (via Approve.disk)`.
- **`handle name: E { ... } in e`** gives its value to `e` under `name`. Each operation has one arm (E0183), `op(a, b) => answer`, whose value is what the asker gets. Asking is a call: the arm runs, and the function goes on with the answer. The arms see the variables around the `handle` and can change them, so a log, a counter or a state is a `let mut` outside:

```
let mut n = 0
handle s: State[Int] {
    get() => n,
    set(v) => { n = v },
} in count_words(s, text)
out.print("{n}")
```

- **`stop v`**, in an arm, ends the whole `handle`, whose value is `v`. Everything between it and the asker is left as in a cancellation: each `defer` and `errdefer` runs, the tasks of a `group` are cancelled and waited for, and `catch` does not see it. An `errdefer tx.rollback()` therefore covers a `@must_finish` value too. `v` has the type of `e`:

```
let r = handle ok: Confirm { ask(what) => stop Err("asked about {what}") } in find(ok, names)
```

- An operation asked of an outer effect from an inner arm goes to the outer `handle`, and its `stop` ends both. A panic in an arm is a panic where it was asked. Under deferred code that a `stop` is running, a `handle` of its own works as anywhere; a `stop` of the same or an outer `handle` there takes the first one's place, and so does a panic.
- **An effect never outlives its `handle`** (E0182). It is asked, or passed to a function with a parameter of its type; it is not stored, returned, sent, given to a task, or taken by a generator. A closure may use it where the closure is only called: as the argument of a list, map or option method, of `catch`, or of a function that does nothing with that parameter but call it or pass it on to another such.
- **Both sides are left by their values** (E0184): no `return`, `?`, `break` or `continue` crosses a `handle`, and a variable that an arm changes is not used after `in`, nor the other way round. For `?`, make the `handle`'s value a Result: `(handle ... in e)?`.
- A `handle` with a `stop` cannot have a `@must_finish` value as its own, nor finish one from outside it after `in` (E0177): a `stop` could come first. One without a `stop` can.
- There is no way to keep what was running and go on with it later, or twice. An arm that has to wait, for a person or a channel, waits, and its task with it.
- `effect`, `handle` and `stop` are words only where these forms are, so a variable can have those names. Inside a string's braces a `handle` needs parentheses, since a `:` there starts a format.
- Asking costs about what calling a closure does. A `handle` with no `stop` in it adds nothing to that, and one with a `stop` what a `catch` does.

### Embedding

A struct can embed another struct by writing its type without a field name. The embedded struct's fields and methods can then be used on the outer struct directly:

```
struct User {
    name: Str,
}

fn greet(self: User) -> Str {
    "hi, {self.name}"
}

struct Admin {
    User,
    level: Int,
}

let a = Admin { User: User { name: "ana" }, level: 3 }
a.name           // "ana", the same as a.User.name
a.greet()        // "hi, ana", the same as a.User.greet()
```

- An embedded struct is an ordinary field named after its type: `User` (and `auth.User` from a module, or `Box[Int]`, are both named by the last part, `User` and `Box`). Reach it explicitly as `a.User`; set it in a literal as `Admin { User: u, level: 3 }`. A literal sets the embedded struct as a whole, never its fields one by one (`Admin { name: "x" }` is E0103). It is stored inline, copied, compared, ordered and printed like any field: `Admin { User: User { name: "ana" }, level: 3 }`.
- Only a struct can be embedded, written with a capital first letter (`User`, `auth.User`, `Box[T]`); an `Int`, an enum or a type parameter is E0121. Two embedded structs with the same name, or an embedded struct and a field with its name, are defined twice (E0106).
- **Lookup.** `a.x` and `a.x()` look at the outer struct's own fields and methods first. Otherwise they look through the embedded structs one depth at a time: first the structs `Admin` embeds, then the ones those embed, and so on, with no limit on depth. The first depth that has `x` wins, so a name nearer the top hides a deeper one. A field access looks for fields and methods; a call looks for methods.
- **Ambiguity.** If two structs at that nearest depth both have `x`, then `a.x` is ambiguous (E0120). That is an error only where `a.x` is used; name the one you mean, as in `a.Left.x`. A struct may embed two structs that share names as long as nothing uses them unqualified.
- **Interfaces.** Promoted methods count toward interfaces, both as bounds (`[T: Greeter]`) and as `dyn Greeter` values, so `Admin` satisfies any interface `User` does, unless it has a method of its own with that name (which must then have the right type), or the name is ambiguous.
- **Composition, not inheritance.** An outer method with the same name as an embedded one (`fn greet(self: Admin)`) hides it on `Admin` values, but does not replace it: `a.User.greet()` still calls `User`'s, and a method of `User` that calls `self.greet()` always calls `User`'s, because its `self` is a `User`. There is no overriding, no `super`, and an `Admin` is not a `User`: pass `a.User` where a `User` is needed.
- Assignment goes through promotion: `a.name = "eva"` changes `a.User.name` (`a` must be `mut`).
- Generic structs can embed and be embedded: `struct Labeled[T] { Box[T], label: Str }` promotes `Box`'s fields and its generic methods. A method written for one instantiation only (`fn f(self: Box[Int])`) is promoted for direct calls, but counts toward interfaces only when the outer struct embeds exactly that type.
- **Privacy.** An embedded struct is a field like any other: `pub User` lets other modules name it, and reach through it. Without `pub`, they see neither `a.User` nor what it promotes, methods included, and it does not count toward interfaces there (E0402, section 18). A promoted method that is private to its module is still private.
- Under the hood the checker rewrites `a.name` to `a.User.name`, and for interfaces adds a method `Admin::greet` that calls `self.User.greet()`; both backends see only ordinary fields and methods.

### Errors: the `Error` interface

Every program can use this interface without declaring it:

```
interface Error {
    fn message(self) -> Str
    fn cause(self) -> Option[dyn Error]
}
```

- `cause` is optional: a type with a `message` method and no `cause` satisfies `Error`, and its `cause()` is `None`. Define `cause` to point at the error underneath, as in `fn cause(self: ConfigError) -> Option[dyn Error] { Some(self.why) }`.
- `Str` (the error of `catch`, and of the `json`, `time` and `regex` modules) and `IoError` (the error of every capability and of `http`) satisfy it. `IoError`'s message is `denied: <text>` for `Denied(text)` and `<text>` for every other variant.
- **The variants of `IoError`** say what a program may want to act on; the text says the rest and is for people, so match on the variant and not on the text:

  | Variant | When |
  | --- | --- |
  | `Denied` | the program has no grant for it, or the capability was narrowed or revoked |
  | `NotFound` | no file, directory, program (`Exec`) or time zone of that name |
  | `AlreadyExists` | something has that name already: `make_dir`, `path.write_new`, `path.make_link` |
  | `TimedOut` | a deadline the program set has passed: `read_within`, `time.within`, a request's `ms`. A connection that could not be made because the other machine never answered is one too |
  | `Refused` | the machine answered that nobody listens on that port |
  | `Closed` | the other side closed or lost the connection, before or in the middle of an answer, or a program started with `Exec` reads no more. A `read` at the end of a connection closed in order is still `Ok("")` |
  | `Failed` | everything else: a disk that is full, a file the operating system does not let the program read, a name that does not resolve, a certificate that does not verify, an answer that makes no sense, or a connection or listener the program itself closed |

  `IoError` ends in `..` (section 18), so a `match` on it needs an arm for the variants it may gain, `_` or a name: `Err(e) => e.message()`. A new variant takes cases out of `Failed`, and a release may move a case from `Failed` to the variant that says it better (section 20).
- `Result[T, dyn Error]` holds any error. In a function that returns it, `?` takes a `Result[_, E]` for any `E` that satisfies `Error` and converts the error to `dyn Error` (section 5). A function can mix `IoError`, `Str` and its own error types without converting them by hand. In a module with a struct or enum of its own called `Error`, as `kube` has, `dyn Error` still means the interface, since only an interface can follow `dyn`.
- `main` returning `Result[_, dyn Error]` reports an error by its message: `error: reading config: denied: fs: not granted`.

```
struct ParseError {
    line: Int,
}

fn message(self: ParseError) -> Str {
    "bad line {self.line}"
}

fn load(fs: Fs) -> Result[Config, dyn Error] {
    let text = fs.read("app.toml")?       // IoError
    let cfg = parse(text)?                 // ParseError
    Ok(cfg)
}
```

### Unions

`A | B` is a type, a union: a value of it is a value of one of its types, and a `match` on it is checked like one on an enum.

```
struct Card {
    last4: Str,
}

struct Transfer {
    iban: Str,
}

type Payment = Card | Transfer

fn label(p: Payment) -> Str {
    match p {
        Card(c) => "card {c.last4}",
        Transfer { iban } => "from {iban}",
    }
}

fn id(x: Int | Str) -> Str {
    match x {
        0 => "none",
        Int(n) => "#{n}",
        Str(s) => s,
    }
}

label(Card { last4: "4242" })     // nothing to wrap the value in
id(7)
```

Use one where the types exist already, or where several functions take different selections of them. An enum is better when the cases belong together and have no life of their own, since its variants can hold anything.

A union of errors is an **error set**. `Result[T, IoError | ParseError]` says exactly which errors a function can return:

```
struct ParseError {
    line: Int,
}

fn message(self: ParseError) -> Str {
    "bad line {self.line}"
}

type LoadError = IoError | ParseError

fn load(fs: Fs) -> Result[Config, LoadError] {
    let text = fs.read("app.toml")?       // IoError
    let cfg = parse(text)?                 // ParseError
    Ok(cfg)
}

fn load_or_default(fs: Fs) -> Result[Config, ParseError] {
    match load(fs) {
        Ok(cfg) => Ok(cfg),
        Err(IoError(_)) => Ok(default()),
        Err(other) => Err(other),          // only ParseError is left
    }
}
```

- **Members** are structs, enums, the number types, `Bool`, `Str` and `Bytes`. Anything else is E0168: a type parameter (which types a union holds must be known where it is written), `dyn Error` (which holds any error by itself), a refined or distinct type, an `Option`, a tuple, a list, a function or a capability. Put one of those in a struct or an enum's variant. So are two types that differ only in their type arguments, `Bad[Int] | Bad[Str]`, and more than 16 members.
- **Order and repeats do not matter**: `A | B`, `B | A` and `A | B | A` are one type, and messages show its members by name. An alias or a union inside a union adds its members: with `LoadError` above, `LoadError | Str` is `IoError | ParseError | Str`. `A | A` is `A`.
- **Going into a union** needs nothing written: a value of one of its types, or of a smaller union, becomes the union where the union is expected (an argument, a field, a `let` with its type, a returned value, `Err(e)`, an item of a list), and `?` does the same with the error it returns (section 5). A number literal is an `Int` or a `Float`: for another number type, write the conversion, `7.to_uint8()`. A whole `Result` does not change its type: with `r: Result[Int, ParseError]`, write `Ok(r?)`.
- **Matching** names one of the types, with a pattern for its value: `Int(n)`, `Card(c)`, `Err(IoError(e))`, `Err(grpc.Status(s))`, `Err(ParseError(_))`. A struct pattern works alone, `Err(ParseError { line })`, so does a literal (`0`, `""`, `true`), and so does a variant that only one of the union's enums has, `Err(Denied(why))`; one that several have is E0104. `IoError` gives way, since it may gain variants: with an enum of the program that also has a `NotFound`, `Err(NotFound(p))` is that enum's, and `Err(IoError(NotFound(p)))` the other. A `match` that leaves out a type, or a variant of one, is E0204 and names it.
- **What is left.** In a `match`, a name that takes the rest holds only the types that no arm before it took: `other` above is a `ParseError`, and with two left it would be the set of those two. An arm with a guard takes nothing, and neither does a pattern that matches only some of a type's values. Inside an or-pattern, and in `if let`, `while let` and `let ... else`, a name holds the whole set.
- **A union satisfies `Error`** when each of its members does: `e.message()` and `e.cause()` are those of the error it holds, `?` turns it into `dyn Error`, it can be the argument for `[E: Error]`, and `main` can return it. It has no other methods, and none can be declared on it (E0110).
- **It prints** as the value it holds, `ParseError { line: 3 }`. Two values of a union are equal when they hold the same type with equal values. It has an order, is a map key and can be sent to a task when each of its members can.
- **Where it is written**: the first `|` is on the line of the type before it. Between a closure's bars a set needs parentheses, `|e: (IoError | ParseError)| e.message()`, since a bare `|` ends the parameters. In a function's result it takes the rest of the type, `fn(Str) -> IoError | ParseError`.

Use an error set when a caller can act on the errors, and `dyn Error` when it only reports them, or adds context: `x? "reading config"` returns a `dyn Error`.

### main

`main` must be one of:

```
fn main(root: Root)
fn main(root: Root) -> Int
fn main(root: Root) -> Result[(), E]
fn main(root: Root) -> Result[Int, E]
fn main()
```

`root` may be left out of any of them. When `main` returns, the program exits with status 0, or with the `Int` it returned (directly or as `Ok(n)`). The operating system keeps only the low 8 bits, so use 0 to 255: `-> Int { 256 + 7 }` exits with 7. If `main` returns `Err(e)`, the program prints `error: <e>` to stderr and exits with status 1; a `dyn Error` prints its `message()`.

```
fn main(root: Root) -> Int {
    let bad = check(root.stdin.read_all())
    if bad > 0 {
        root.stdout.print("{bad} problems")
        return 2
    }
    0
}
```

There is no `exit` function: the exit code is what `main` returns, so groups finish, everything is freed, and no function deep in the program can end it.

## 5. Expressions

### Precedence

From loosest to tightest. All binary operators are left-associative.

| Level | Operators |
| --- | --- |
| 1 | `\|>` |
| 2 | `\|\|` |
| 3 | `&&` |
| 4 | `==` `!=` |
| 5 | `<` `<=` `>` `>=` |
| 6 | `..<` |
| 7 | `+` `-` `+%` `-%` `\|` `^` |
| 8 | `*` `/` `%` `*%` `&` `<<` `>>` |
| 9 | `??` |
| 10 | unary `-` `!` `~` |
| 11 | call `f(x)`, index `a[i]`, field `p.x`, method `s.len()`, safe navigation `a?.b`, `?` |

### Operators

| Operator | Operands | Result |
| --- | --- | --- |
| `+` | an integer type, `Float`, `Float32`, `Str`, `Bytes`, `List[T]` (concatenation) | same type |
| `-` `*` `/` | an integer type, `Float`, `Float32` | same type |
| `%` | an integer type | same type |
| `+%` `-%` `*%` | an integer type: as `+`, `-` and `*`, wrapping past the range | same type |
| `<` `<=` `>` `>=` | any ordered type (below) | `Bool` |
| `==` `!=` | any type except functions, channels, `Atomic`s, `Shared`s, `dyn` values and capabilities, and values holding any of them however deep, such as `List[Atomic]` or `Option[fn() -> Int]` (E0201, as for the built-ins that compare, such as `contains`); structural equality | `Bool` |
| `&&` `\|\|` | `Bool`, short-circuit | `Bool` |
| `..<` | `Int` | `List[Int]`: `lo..<hi` counts up from `lo`, stopping before `hi` |
| `-x` | `Int`, `Int8`, `Int16`, `Int32`, `Float`, `Float32` (not the `UInt` types) | same type |
| `!x` | `Bool` | `Bool` |
| `&` `\|` `^` | an integer type: bitwise and, or, exclusive or; a flag set (section 4, Bits types), which takes `-` too | same type |
| `<<` `>>` | an integer type: shift left, shift right (keeping the sign of a signed type, shifting in zeros for a `UInt` type) | same type |
| `~x` | an integer type: every bit flipped (`-x - 1` for a signed one) | same type |

The integer types are `Int` (also called `Int64`), `Int8`, `Int16`, `Int32` and `UInt8` to `UInt64`. A shift of a fixed-size one by the width or more gives 0 (or -1 for a negative signed value under `>>`).

**Overflow.** `+`, `-` and `*` on integers whose result does not fit the type panic, `integer overflow`, with the line; so do `-x` and `x / -1` of the smallest value, `abs()` of it, `xs.sum()` and `d.to(unit)`. This is the same in every build, release included, and in `limen eval`. Code that means to wrap, such as a hash, says so: `a +% b`, `a -% b` and `a *% b` keep the low bits of the result, as two's complement, and never panic. They bind as `+`, `-` and `*` do, take integers only (E0201 for a `Float` or a `Simd`) and are not operators a type can define. What drops bits by its nature does not panic: the shifts and the conversions (`n.to_uint8()`). A `Simd`'s lanes wrap under the plain operators, and so does `Atomic.add`.

The bitwise operators bind as in Go: `|` and `^` with `+`, `&` and the shifts with `*`, so `x & mask == 0` is `(x & mask) == 0` and `a + b << 2` is `a + (b << 2)`. `|` between two expressions is always this operator; a closure's `|x|` and an or-pattern's `A | B` are where an expression cannot be. A shift count of 64 or more shifts every bit out: `x << 64` is `0` and `x >> 64` is `0` or `-1` by the sign of `x`; a negative count panics (`negative shift count`), the same in both backends. `>>` is arithmetic; `x.shift_right_unsigned(n)` shifts in zeros instead (section 11).

Both operands must have the same type. The **ordered** types are the integer types, `Float`, `Float32`, `Str` and `Bytes` (byte order), `Bool` (`false` first), `()`, and lists, arrays, tuples, structs and enums whose items are ordered. Those compare item by item: lists and arrays lexicographically (a prefix comes first), tuples and structs field by field in declaration order, enums by variant in declaration order and then by payload, so `None` sorts after every `Some`. Maps, functions, capabilities, channels, `dyn` values and type parameters have no order (E0201), unless the type parameter has the bound `Ordered` or `Key` (section 4). On `Int`, `/` truncates toward zero, `%` takes the sign of the dividend, and division or remainder by zero panics. On `Float` and `Float32`, comparisons follow IEEE, so NaN is unequal to everything, and division by zero gives infinity. Inside a list, tuple, struct or enum, and in `sort()`, floats use a total order with NaN first, so sorting never misbehaves.

On a `Simd[T, N]`, `+`, `-`, `*` and `/` take number lanes, `%`, `<<` and `>>` integer lanes, and `&`, `|` and `^` integer or `Bool` lanes; `-x` takes the lanes `-x` takes, and `~x` integer lanes. Each works lane by lane, giving lane `i` what the scalar operator gives lane `i` of each operand, so a division by zero in any lane panics, as for the scalar; but a lane whose result does not fit wraps. The right operand may be a scalar of the lane type, which goes in every lane: `v * 2.0`, `bytes >> 4`. `==` and `!=` compare every lane and give one `Bool`. `<`, `<=`, `>` and `>=` are refused (E0201), because a vector has no single order: the methods `lt`, `le`, `gt` and `ge` compare lane by lane and give a `Simd[Bool, N]`, a mask (section 11).

### Operators on a program's own types

A struct or enum the program declares gets an operator by having the method it calls. The set is fixed, and no other symbol can be given a meaning:

| Operator | Calls |
| --- | --- |
| `a + b`, `a - b`, `a * b`, `a / b`, `a % b` | `a.add(b)`, `a.sub(b)`, `a.mul(b)`, `a.div(b)`, `a.rem(b)` |
| `-a` | `a.neg()` |
| `a == b`, `a != b` | `a.eq(b)`, `!a.eq(b)` |
| `a < b`, `a >= b` | `a.lt(b)`, `!a.lt(b)` |
| `a > b`, `a <= b` | `b.lt(a)`, `!b.lt(a)`, with `a` still evaluated first |

```
struct Vec2 {
    x: Float,
    y: Float,
}

fn add(self: Vec2, o: Vec2) -> Vec2 { Vec2 { x: self.x + o.x, y: self.y + o.y } }
fn mul(self: Vec2, k: Float) -> Vec2 { Vec2 { x: self.x * k, y: self.y * k } }
fn neg(self: Vec2) -> Vec2 { Vec2 { x: -self.x, y: -self.y } }

let p = -a + b * 2.0            // a.neg().add(b.mul(2.0))
```

- The operator is the method call, nothing more: the left operand is the receiver, so the type is known from it (`2.0 * v` is a `Float` times a `Vec2`, refused), and everything about the call (privacy, E0402; deprecation, W0003) is the method's.
- The method has the operator's shape (E0119): `add`, `sub`, `mul`, `div` and `rem` take one value besides `self`, of any type, and give any type, so `v * 2.0` and `money / 3` can be written; `neg` takes none; `eq` and `lt` take another value of the same type and give a `Bool`.
- The method must be **pure** (section 9), so `a + b` can never use a capability (E0119): no parameter is `mut`, nothing it takes, the operands included, holds a capability, a function, a channel, an `Atomic` or a `Shared`, and its type parameters have no bounds but `Ordered` and `Key`, whose methods it could otherwise call.
- A type without the method has no operator: `+` on a struct with no `add` is E0201, which names the method to write. `==` and `<` are the exception, as structs and enums already compare field by field (section 5, above); a type with `eq` or `lt` compares with its own method instead, and only where it is the operand itself: `==` on a list, a tuple or a struct holding it, `sort()`, `min()`, `distinct()`, `contains()`, map keys and the bounds `Ordered` and `Key` still compare field by field. A type that wants one order everywhere writes its fields so that order is the right one, as `bigint` and `decimal` do.
- A type parameter has no operators of this kind, even with a bound whose interface declares `add`: in `fn sum[T: Add](xs: List[T])`, write `x.add(y)`.
- The built-in types keep their operators: a method a file adds to `Int` or `Str` (section 4) never changes what `+` does, and a `Simd`'s operators are its own (above). A refined type's operators (section 4) are its base's, whatever methods it has.

### Literals and constructors

- `[1, 2, 3]` is a `List[Int]`. Where an `Array[T, N]` is expected (an annotated `let`, an argument, a field), a list literal of exactly `N` elements builds the array. A wrong count is error E0201.
- Struct literal: `Pair { first: 1, second: "a" }`. Every field must be set (E0206). `Pair { first, second }` is shorthand for `first: first`, and `..value` at the end takes the other fields from another struct (section 4, Structs made from another). A struct literal cannot appear directly as the condition of `if`, `while`, `for` or `match`; wrap it in parentheses.
- Copy with changes: `{ p with x: 3, y: 4 }` is a new struct value equal to `p` except for the fields named, as in F# and C#'s `with`. The base is any expression of a struct type (E0201 otherwise), `default()` included where the type is known; each field must exist (E0103), appear once (E0106) and have the field's type, and the shorthand `{ p with name }` works as in a literal. The fields not named are kept, so nothing is "missing". `..patch` at the end changes the fields that are `Some` in another struct (section 4, Structs made from another). `with` must follow the base on the same line; the fields may go on their own lines. The base is evaluated first, then the new values in order, except that a base that is just a variable is read after them, which only matters if a field expression assigns to that variable. Natively, when the base is not used afterwards (`p = { p with x: p.x + 1 }`, or a parameter returned changed), its storage is reused: the replaced fields are overwritten in place and the others are not touched; otherwise the struct is copied first.
- Enum variants are built by name: `Some(3)`, `None`, `Circle(1.0)`, `Point`. A bare name means a variant of the file's own enums first, then of the prelude (`Some`, `None`, `Ok`, `Err`, `Denied`, `Failed`), then of other modules' enums, so a module's `Num` never clashes with `json.Num`, and a file that defines its own `Some` shadows the prelude's. `IoError`'s variants but `Denied` and `Failed` come after those of the modules the file uses, since it may gain more: where `term` has a `Closed`, `Closed` is `term`'s and the other is `IoError.Closed`. If two enums at the nearest of those levels define the name, qualify it: `Shape.Point` or `json.Num(1.0)` (E0104), or `geo.Shape.Point` when two enums of one module define it. In patterns the type being matched decides, so qualifying is rarely needed there.

### Blocks, if and match

- A block `{ ... }` is an expression; its value is the last expression without `;`.
- `if c { a } else { b }` is an expression, and both branches must have the same type. `if` without `else` has type `()`, so its block must also be `()` (E0203). `else if` chains are allowed, and `else` may start a new line.
- `match` (section 7) is an expression.
- `if let PATTERN = EXPR { ... }` runs its body when the pattern matches, and is an expression as `if` is; `while let` loops while it matches, and `let PATTERN = EXPR else { ... }` leaves when it does not (section 6).

### Closures

`|x, y: Int| expr` or `|| expr`. Parameter types are optional when the context gives them (`xs.map(|x| x + 1)`). The context reaches into list and tuple literals, so a closure inside one gets its types from the type expected there: `let ops: List[(Str, fn(Int, Int) -> Int)] = [("add", |a, b| a + b)]`, or a function returning `List[http.Route]` whose body is `[("GET /", |r, p| ...)]`. A closure captures the variables it uses **by value**, when it is created, and it cannot assign to them (E0205). Inside a closure, `return` and `?` leave the closure, not the enclosing function.

A closure parameter can be `mut`, written with its type: `|mut a: Acc, x: Int|`. Inside, it is a `mut` variable for the call, and the caller's place, as in a function (section 4); the closure's type marks it, `fn(mut Acc, Int)`, and a call passes it `mut place`. Captured variables still cannot be assigned (E0205).

```
fn each(xs: List[Int], mut acc: Acc, f: fn(mut Acc, Int)) {
    for x in xs {
        f(mut acc, x)
    }
}

each(xs, mut total, |mut a: Acc, x: Int| {
    a.sum = a.sum + x
})
```

Without its type, `|mut a|` is E0003. A closure passed where a function type has a `mut` parameter declares that parameter `mut`, with its type: `|a, x| ...` there is E0201, with the form to write in the note.

**Trailing closures.** A block written right after a call's parentheses, on the same line, is a closure passed as the last argument. Its parameters, if any, come first inside the braces:

```
let big = xs.filter { |x| x > 10 }        // xs.filter(|x| x > 10)
each(rows) { |row|                        // each(rows, |row| { ... })
    out.print(row.name)
}
let r = catch { risky() }                 // catch(|| { risky() })
group g {
    g.go { fetch(net, url) }              // g.go(|| { fetch(net, url) })
}
```

- With no other arguments the parentheses can go: `catch { ... }`, `xs.map { |x| x * 2 }`. After a plain name, only a lowercase one: `Point { x: 1 }` is still a struct literal.
- The closure is always the last argument, after named ones too: `retry(times: 3) { |n| attempt(n) }` (a closure written last after named arguments fills the last parameter).
- **Not in a condition.** In the head of `if`, `while`, `for` and `match` (and a group's `until`), `{` starts the body, as with struct literals, so a trailing closure there is error E0003. Pass the closure in the parentheses, `if xs.filter(|x| x > 1).len() > 0 {`, or wrap the whole condition in parentheses.
- It is the same closure as `|x| { ... }`: same types, same captures. `limen fmt` keeps whichever form was written (and drops the empty `()` in `f() { ... }`).
- There is one trailing closure per call; `f(a) { ... } { ... }` is not two.

### The `?` operator

On a `Result[T, E]`, `e?` evaluates to the `Ok` value or returns `Err(e)` from the enclosing function, which must return `Result[_, E]` with the same `E`, an error set that has every error of `E` (`Result[_, IoError | ParseError]`, section 4), or `Result[_, dyn Error]` when `E` satisfies `Error`; then the error converts to the set or to `dyn Error`. Any other error type is E0202, which offers to add what is missing to the function's error set, or to change its error type to `dyn Error` when both types satisfy `Error`. Convert errors by hand with `.map_error(|e| ...)`. On an `Option[T]`, `?` returns `None` from a function returning `Option`.

A string after `?` on the same line adds context: `x? "reading config"` returns early with an error whose message is `reading config: <the error's message>` and whose `cause()` is the original error. The function must return `Result[_, dyn Error]` (E0202, with a fix that changes its error type), and the error must satisfy `Error`. The string can interpolate (`"reading {path}"`) and is built only when there is an error. On an `Option`, `opt? "no port set"` returns an error with that message and no cause, so a missing value becomes an error in one step. The wrapper is the prelude struct `WrappedError { context: Str, inner: dyn Error }`; the `errors` module (section 19) walks and prints the chain.

```
fn start(fs: Fs, all: Map[Str, Str]) -> Result[Server, dyn Error] {
    let text = fs.read("app.toml")? "reading config"
    let port = all.get("port")? "no port set"
    let cfg = parse(text)? "parsing config"
    ...
}
```

The context is a string after `?`, rather than a method such as `.context("...")?`, so the common case stays one short step that reads like the comment it replaces, and the string is evaluated only on the error path.

### Safe navigation: `?.`

On an `Option`, `a?.b` reaches into the value if there is one: it is `None` when `a` is `None`, and otherwise `Some` of `.b` on the value inside. It works with fields, methods and tuple fields (`a?.len()`, `t?.0`), and `None` short-circuits **the whole chain** to its right, as in C# and TypeScript: in `user?.name.len()`, `.len()` runs only when there is a user, and the result is an `Option[Int]`.

```
let city = user?.address?.city ?? "unknown"
```

- The result is an `Option` once, never nested: if the chain's own result is already an `Option` (here `address` is an `Option[Address]`, and `xs?.get(0)` returns one), it is the result as is, as in Swift and Kotlin. So `user?.address?.city` is an `Option[Str]`.
- The left side must be an `Option` (E0201 otherwise; a value that is always there takes a plain `.`). On a `Result`, `e?.name` is E0201 too: `?.` is one symbol, so to return early on `Err` and then use the value write `(e?).name`.
- The chain is the postfix operations after `?.`: fields, method calls, calls, indexes and further `?.`. It ends at a binary operator, so `??` (which binds tighter than arithmetic) applies to the whole chain, and it ends at a postfix `?`, which applies to the whole chain too: `find(id)?.address?.city?` returns `None` from the function when any step is missing.
- `?.` can start a line, like `.`. It cannot be assigned to (E0209).

### Pipes

`x |> f(a, b)` is `f(x, a, b)`: the value on the left goes in as the **first** argument of the call on the right, as in F# and Elixir. A pipeline reads in the order things happen:

```
let report = read_orders(text)
    |> list.sort_by(|a, b| a.total > b.total)
    |> top(10)
    |> summarize
```

- The right side is a call `f(a)`, a method or module call `r.m(a)` or `list.sort_by(less)` (the value goes in after the receiver: `x |> r.m(a)` is `r.m(x, a)`), a bare function or closure `f`, `list.sum`, `(|n| n * 2)`, which is called with the value alone, or one of those followed by `?`: `text |> parse()?` is `parse(text)?`. Anything else is error E0003.
- `|>` is the loosest operator, below `||`, and left-associative: `a + b |> f` is `f(a + b)`, and `x |> f |> g` is `g(f(x))`. To use a pipeline's result in a larger expression, put it in parentheses or a `let`: `(xs |> total) + 1`, `(user |> find) ?? guest`.
- A line may start with `|>`, so a pipeline can be written one step per line, like a method chain.
- A pipe is exactly the call it stands for, so it type-checks and evaluates as that call: `x |> r.m(a)` evaluates `r`, then `x`, then `a`.

### Calls

`f(a, b)` calls a function or closure. The number of arguments must match (E0107). `panic(msg: Str)` aborts the program with a message and source location; it can be used where any type is expected.

**Code still to be written.** `todo()`, or `todo(msg: Str)` to say what is missing, stands for it. Like `panic` it can be used where any type is expected, and as the `else` of a `let`, so the rest of the program is checked around the gap, built and run:

```
fn charge(order: Order, db: postgres.Db) -> Result[Receipt, Str] {
    let total = order.total()
    todo("charge the card")
}
```

- Each one is warning W0008, which says what goes there and what it could be made from: "this is not written yet: a value of type `Result[Receipt, Str]` goes here", with the note "in scope: `order: Order`, `db: postgres.Db`, `total: Int`" (the 8 bound nearest to it, when there are more; names that start with `_` are left out). Where no value is needed, as in a statement, it says only that the code is not written yet.
- When the program reaches it, it panics (section 15) with `not written yet: charge the card`, or `not written yet` without a message.
- `limen check --strict` fails while one is left, as it does on every warning. The lints for what a function never uses (L0001, L0003) wait until its `todo`s are gone.
- A `@const` function that reaches one does not build (E0163), since the compiler runs it.
- It is a built-in function and no keyword, so its parentheses are needed: a variable or function of the program's own named `todo` is the one meant where it is in scope.

Evaluation order is left to right: the callee (or a method's receiver), then the arguments in the order they are written. For assignment, the right-hand side is evaluated first, then the target's indexes and keys left to right, each exactly once; a variable used as an index is read where it is written, and the root variable is written as it is after them.

**`mut` arguments.** `f(mut place)` passes a place to a `mut` parameter (section 4), and the callee changes that place. The place's indexes are evaluated where the argument is written, left to right, as written; a plain argument holds the value it had where it is written. A named argument can be `mut` too: `bump(n: mut k)`. It is the same for every callee with `mut` parameters: a function or method, an interface method called on a bounded or `dyn` value, a closure or function value, whose type marks them (`fn(mut Int)`), and a foreign function (section 9). A message about a closure or function value names it as the call writes it ("`g` changes its first parameter").

**Named arguments.** An argument can name the parameter it is for, which reads better than a row of bare numbers and booleans:

```
fn connect(host: Str, port: Int, retries: Int) -> Conn { ... }

connect(host, retries: 3, port: 443)
server.describe(prefix: "to", upper: true)
```

- Positional arguments come first, then named ones in any order. A named argument is `name: expr`, with the parameter's name as declared.
- Every parameter is passed exactly once, except one with a default value (section 4), which may be left out; leaving out any other is E0107. A named argument skips the defaults before it: `connect(host, port, retries: 1)` leaves the others between at their defaults.
- They work for functions and methods declared with `fn`, generic ones included, for methods called through an interface bound or a `dyn` value (the names are the interface's), and for functions of other modules. They do not work where the callee has no parameter names: closures and other function values (a type like `fn(Int) -> Int` has none), enum variants, built-in methods and functions, and foreign functions. A label there is E0122, with a fix that removes it.
- An unknown name, a parameter passed twice, and a positional argument after a named one are E0122 (except a closure written last, which fills the last parameter: that is how a trailing closure combines with labels). When the right name is clear (one unknown label and one parameter left over, or a positional argument where one parameter is missing) the error carries a fix.
- The arguments run in the order they are written, not in the parameter order, so `connect(retries: next(), port: other())` calls `next` first. Renaming a parameter changes the labels callers can use: it is part of the function's interface, like its types.

## 6. Statements

```
let x = 1                 // immutable
let mut xs: List[Int] = []
x = 2                     // error E0205: not mut
xs = [1]
xs[0] = 5                 // through index and field paths, if the root variable is mut
p.first = 3
xs.push(4)                // also needs mut
return value
while cond { ... }
for x in list_or_array { ... }
for x in an_iter { ... }   // an `Iter[T]`: a generator's values, or `.iter()` of a collection
yield value               // in a generator: hand out the next value
for i in 0..<n { ... }    // 0, 1, ..., n - 1
let (a, b) = pair         // unpack a tuple
let Point { x, y } = p    // unpack a struct (`..` for the fields left out)
let Some(user) = found else { return }   // any pattern; `else` leaves when it fails
if let Some(v) = cache.get(k) && v > 0 { ... }
while let Some(job) = jobs.pop() { ... }
(x, p) = step(p)?         // assign a tuple's items to existing variables
for (k, v) in m.entries() { ... }
for Todo { id, title, .. } in todos { ... }
m[key] = value            // insert into a map (needs mut)
break
continue
outer: for row in grid { ... }   // a label, for `break outer` and `continue outer`
defer f.close()           // runs when the enclosing block is left
defer { ... }
errdefer undo()           // runs when it is left because the function fails
expr
```

- Parameters, unless declared `mut` (section 4), and pattern bindings are immutable. Use `let mut y = y` to get a mutable copy.
- `for` iterates over a snapshot: changing the list inside the loop does not affect the iteration. Over a range, both bounds are evaluated once, before the first iteration.
- `break` and `continue` only work inside loops, not across closures (E0208).
- A `while` or `for` (any form: `while let`, `for (k, v) in ...`) can have a label, a name and a `:` before it on the same line: `outer: for row in grid { ... }`. `break outer` and `continue outer`, with the label on the same line, leave or continue that loop from any loop inside it, running the `defer`s and dropping the values of every block they leave, as a plain `break` does on the way out. Without a label, `break` and `continue` take the innermost loop, as before. A label is seen by the `break` and `continue` in its loop's body, but not inside a closure, `group` or `defer` there, which cannot leave the loop at all; a label no loop around has, and a label a loop around already has, are E0208. Labels are local to the loop: two loops one after the other can both be `outer`.

```limen
fn find(grid: List[List[Int]], want: Int) -> Option[(Int, Int)] {
    let mut found = None
    rows: for i in 0..<grid.len() {
        for j in 0..<grid[i].len() {
            if grid[i][j] == want {
                found = Some((i, j))
                break rows
            }
        }
    }
    found
}
```
- Only variables, fields, list or array elements, bytes of `Bytes` (`b[i] = 255`) and map entries, and paths through them such as `m[k].x` or `xs[i].tags[j]`, can be assigned (E0209). A byte of `Bytes` cannot be passed as `mut` (E0209): assign it instead.

### if let, while let and let ... else

A pattern that can fail (section 7) can also stand in a condition, or in a `let` with an `else`, where a `match` would need a second arm that does nothing:

```
if let Some((_, dep)) = deps.find(|d| d.0 == name) {
    libs.push(dep)
}

let kind = if let TList(el) = t && let PInt(k) = p.desc && k > 0 {
    Sized(el, k)
} else if let TMap(_, v) = t {
    Keyed(v)
} else {
    Other
}

while let Some(v) = jobs.recv() {
    sum = sum + v
}

let [name, url, rev] = line.split(" ") else {
    return Err("expected NAME URL REV")
}
```

- **Conditions.** The condition of an `if` or a `while` is one or more parts joined by `&&`; a part is an expression or `let PATTERN = EXPR`. Parts run left to right and stop at the first that fails. The names a pattern binds are visible in the parts after it and in the body, not in the `else`. `&& cond` after a `let` is its guard; there is no `if let P = e if cond`.
- `EXPR` is what binds tighter than `&&`: `let x = a == b && c` is `(let x = a == b) && c`. `||` and `|>` beside a `let` at the condition's top need parentheses (E0003), `(a || b) && let P = e` or `let P = (x |> f)`, since with `||` the names would not always be bound. `let` is not an expression: `(let P = e)`, `!let ...`, `f(let P = e)` and a `let` in a `match` guard are E0003. As in any condition, `{` starts the body, so a struct literal or a trailing closure in `EXPR` takes parentheses; the pattern before `=` does not: `if let Point { x: 0, y } = p { ... }`.
- **`if let` is an expression**, as `if` is: with an `else` both branches have one type, and the type expected of the whole reaches each branch (a `dyn`, a closure); without one the body is `()` (E0203). `else if let` and `else if` mix freely.
- **`while let`** runs its body while the whole condition holds. `break`, `continue`, `return`, `?` and `defer` behave in it as in a `while`.
- **`let PATTERN = EXPR else { ... }`.** The names are bound from the next statement on, and not in the `else`. The `else` block must leave (E0216): its end cannot be reached, because one of its statements or its last expression is a `return`, `break` or `continue`, a call of `panic` or `todo`, a block that leaves, or an `if` with an `else`, an `if let` with an `else` or a `match` all of whose branches leave. A function that always panics does not count, since its type does not say so; nor does `while true`. Here nothing in `EXPR` needs parentheses, since `else` ends it: `let Some(u) = users.find { |u| u.id == id } else { ... }`. `else` may start a new line. The names are immutable, as every pattern's are (`let mut P = e else` is E0003), and a type annotation goes on what is matched, not on the `let`. `??` stays the way to say it for `Some(x)` and `Ok(x)` alone: `let u = found ?? { return }`.
- **`let` without `else`** takes any pattern that covers its type: `let Wrap(n) = w` when `Wrap` is the enum's only variant. One that does not, `let Some(x) = o`, is E0204, with a fix that adds `else { todo() }`. `let NAME = e` is always a new variable, whatever the case of `NAME`; with an `else`, `let None = o else { ... }` reads `None` as the variant, as a pattern does.
- Every pattern of section 7 works in all three forms. One that always matches is allowed, with warning W0002: `if let x = f()`, or `let Wrap(n) = w else { ... }`, whose `else` never runs.
- They are written the way they are read: `fmt` keeps them, and the type checker, `eval` and both code generators see them as the `match` they stand for. `limen lint` reports a `match` that one of them would say (L0006).

### Tuple assignment

`(a, b) = value` assigns the items of a tuple to places that already exist, the way `let (a, b) = value` makes new names:

```
let mut x = 0
let mut p = start
(x, p) = parse_number(p)?     // value and new position, both kept
(a, b) = (b, a)               // swap
((lo, hi), _) = bounds()      // nested; `_` ignores an item
(best.score, scores[i]) = (s, s * 2)
```

- The right side is evaluated first, completely, then each target is assigned from left to right. A target's own index or path is evaluated when that target is assigned, so in `(i, xs[i]) = (1, 5)` the element written is `xs[1]`.
- A target is anything an assignment can have on its left (section 6 above: a `mut` variable, a field, a list element, a map entry, a path through them), `_`, or a nested tuple of targets. Each one is checked against its item's type as a plain assignment is: E0205 when it is not `mut`, E0201 when the type differs.
- The right side must be a tuple with one item per target (E0211).

### defer

`defer` takes a block, or one statement other than `let` (`defer f.close()`, `defer count = count + 1`), and runs it when the enclosing block is left, however it is left:

```
fn copy(fs: Fs, from: Str, to: Str) -> Result[(), IoError] {
    let log = Logger { lines: [] }
    defer log.flush()                       // runs last
    let data = fs.read(from)?               // `?` leaving early runs it too
    defer {
        log.add("copied {data.len()} bytes")  // runs first
    }
    fs.write(to, data)
}
```

- It is scoped to its block, like Swift's and unlike Go's (which waits for the function): a `defer` inside a loop body runs at the end of every iteration, and one inside an `if` branch when that branch ends.
- It runs on every way out: the end of the block, `return`, `?`, a `break` or `continue` that leaves the block, a panic, and a task's cancellation. After a panic or a cancellation the deferred body runs and the panic or cancellation then carries on, so `catch` still sees the panic and cancelled tasks still end.
- Several defers in one block run in reverse order: the last one written runs first.
- The body sees the names in scope at the `defer`, with their values at the time it runs: a variable assigned after the `defer` is seen with its new value, but a `let` after the `defer` that reuses a name does not change what the body refers to.
- The body cannot leave: no `return`, no `?`, and no `break` or `continue` for a loop outside it (E0115). Its value is discarded.
- A panic inside a deferred body replaces the one that was leaving the block, if any.
- In a native build, the variables a deferred body reads, and those declared before the `defer` that the code after it changes, are kept in memory rather than registers, so after a panic the body sees their latest values. Everything else compiles as usual; a cleanup `defer` costs nothing measurable in a hot loop.

### errdefer

`errdefer` is a `defer` that runs only when the function fails. It undoes half-finished work:

```
fn roll_out(cluster: Cluster, pod: Pod) -> Result[Pod, IoError] {
    let made = cluster.create(pod)?
    errdefer {
        let _ = cluster.delete(made)   // only if a later step fails
    }
    cluster.wait_ready(made)?
    cluster.expose(made)?
    Ok(made)
}
```

- The function fails when, with control in the `errdefer`'s block or in one inside it:
  - it returns an `Err` or a `None`: by `?`, by `return`, or because the block's value is the function's own (the block is its body, or the last value of its body through blocks and the branches of `if`, `match` and `select`). A value known only at run time is tested then. Only the outer layer counts: `Ok(None)` is a success.
  - it panics, whether or not a `catch` further out stops the panic.
  - its task is cancelled, or the deadline of the `group` whose body it is in passes.
- Nothing else is a failure: the end of a block after which the function goes on (a loop's round, a branch that is a statement, `let r = { ... }` even when `r` is an `Err`), `break`, `continue`, and returning any other value. A function that returns neither a `Result` nor an `Option` fails only by a panic or a cancellation. A type parameter counts as the type it stands for.
- A closure is a function of its own: an `errdefer` in it goes by what the closure returns.
- Everything else is as for `defer`: it takes a block or one statement other than `let`, sees the same names, cannot be left (E0115), and no `yield` can follow it in its block (E0134). `defer`s and `errdefer`s of one block run together, the last one written first.
- A panic in a deferred body is a failure too, so the `errdefer`s written before that `defer` run.

### Generators: `yield` and `Iter[T]`

A function whose body has a `yield`, outside its closures, is a generator: it returns an `Iter[T]` and hands out its values one at a time, running only as far as the code reading it asks. A tree walk, a paginated API or a tokenizer needs no channel, task or callback:

```
fn walk(t: Tree) -> Iter[Int] {
    match t {
        Leaf => {},
        Node(l, v, r) => {
            for x in walk(l) { yield x }
            yield v
            for x in walk(r) { yield x }
        },
    }
}

fn naturals() -> Iter[Int] {
    let mut i = 0
    while true {
        yield i
        i = i + 1
    }
}

let firsts = naturals().filter(|x| x % 3 == 0).map(|x| x * x).take(4).to_list()   // [0, 9, 36, 81]
for x in walk(tree) { ... }
```

- `Iter[T]` is the prelude's interface `interface Iter[T] { fn next(mut self) -> Option[T] }`, used as a `dyn` value: `next()` runs the generator to its next `yield` and returns `Some` of the value, or `None` once the body has ended (and on every call after). Any `dyn Iter[T]`-shaped value of your own (a struct with `fn next(mut self: S) -> Option[T]`) is an `Iter[T]` as well.
- `for x in it` reads an `Iter` until `None`; `break` stops reading, and what was not read never runs. The steps over an `Iter` (`map`, `filter`, `take`, `skip`, `flat_map`, `chunks` and the others in section 11) are lazy: nothing runs until a value is pulled, and `take(n)` never pulls more than `n`. `to_list`, `fold`, `find` and the others that give an answer read the values there and then.
- `.iter()` reads a `List`, a `Map` (its entries, `(K, V)`, in insertion order) and a `Set` (`collections`) the same way, and `stream.lines` and `stream.chunks` read a file. `List.map` and the other list methods stay eager and return lists.
- An `Iter` is a value, as everything is: `let b = a` copies where `a` had got to, and each reads on separately. Like a closure, it can hold a capability, so it has none of `==`, an order or a printed form beyond its type, and it is not sendable.
- `yield e` is a statement; `e` has type `T`. The body has no value of its own: it ends at its last statement, or at `return` with no value, and then the `Iter` gives `None`. `return value` in a generator is E0134, as is a `yield` in a function that does not return `Iter[T]`, in a closure, in a `defer` or `errdefer` body, inside a `group`, or after one of those two in a block around it (a generator can be dropped before it ends, and that deferred code would never run), and a `mut` parameter (the caller's place is gone by the time the body runs).
- A generator compiles to a state machine, natively and in `eval`: its variables live in a struct between values, and `next()` resumes where the last `yield` left. No stack is switched, so it needs no task or fiber and runs in `limen eval` too, and a value it holds is freed when the `Iter` is dropped, read to the end or not.

## 7. Patterns

Used in `match` arms, and in `if let`, `while let` and `let` (section 6):

| Pattern | Matches |
| --- | --- |
| `_` | anything |
| `name` (lowercase) | anything, binding it to `name` |
| `42`, `-1`, `"text"`, `true` | that literal; an integer literal matches a value of a fixed-size integer type too (`Int8`, `UInt16`, ...), and must fit in it |
| `Variant` (uppercase) | a payload-less variant |
| `Variant(p1, p2)` | a variant, matching its payload against sub-patterns |
| `Enum.Variant(...)`, `geo.Variant(...)`, `geo.Enum.Variant(...)` | a variant, qualified by its enum, its module or both |
| `Card(p)`, `Int(p)`, `grpc.Status(p)` | one of the types of a union, by its name, matching the value against `p` (section 4) |
| `(p1, p2)` | a tuple, matching each item |
| `[]`, `[p1, p2]` | a list of exactly that length, matching each item |
| `[p1, ..]`, `[.., pn]`, `[p1, ..rest]` | a list at least that long; `..rest` binds the items it skips, as a list |
| `bytes[0x82, len: u8, body: bytes(len), ..rest]` | a `Bytes` that is laid out so, from its first byte to its last |
| `p1 \| p2` | either pattern: an or-pattern |
| `Point { x, y: 0 }`, `Point { x, .. }` | a struct or a `bits` type, matching the fields it names; `geo.Point { ... }` for another module's |
| `p as name` | what `p` matches, binding the whole value to `name` as well |

```
match shape {
    Circle(r) => 3.14159 * r * r,
    Rect(w, h) => w * h,
    Point => 0.0,
}
```

**Or-patterns.** `p1 | p2 | ...` matches when any alternative does, tried from left to right. It can stand for a whole arm or for a part of a pattern: `Keyword("fn") | Keyword("let") => ...`, `Some(1 | 2)`, `(Red | Green, n)`. Every alternative must bind the same names with the same types, so the arm's body can use them whichever one matched (E0210): `Circle(r) | Ring(r, _) => r`.

**The rest: `..`.** In a variant or tuple pattern, `..` stands for all the items not written out: `SLet(name, ..)` matches an `SLet` whatever its other fields, and `(first, ..)` any tuple, taking its first item. It may come anywhere among the items, at most once per pattern: `(.., last)`, `Rect(w, .., h)` are fine. The type being matched says how many items it stands for, possibly none; writing more items than the value has is E0107. In a variant or tuple `..` cannot be named.

**List patterns.** `[p1, p2]` matches a list of exactly two items. With a `..` it matches any list at least as long as the items written: `[first, ..]` a list with at least one item, `[.., last]` likewise from the end, `[first, .., last]` one with at least two (for one item, `first` and `last` would be the same item, so that list does not match). In a list, the rest can be named: `[first, ..rest]` binds `rest` to a new `List` of the items after `first`, `[..init, last]` to those before `last`. One `..` per list.

```
match tokens {
    [] => "empty",
    [only] => "just {only}",
    [first, ..rest] => "{first}, then {rest.len()} more",
}
```

**Byte patterns.** `bytes[...]` matches a `Bytes` whose bytes are its items, one after another, with nothing left over:

```
match frame {
    bytes["PING", id: u32_be] => pong(id),
    bytes[0x82, len: u8, body: bytes(len), ..rest] => message(body, rest),
    _ => wait_for_more(),
}
```

| Item | Bytes | Value |
| --- | --- | --- |
| `p` | 1 | a `UInt8`, matched against the pattern `p`: `0x82`, `_`, `kind`, `1 \| 2 as n` |
| `"text"` | the string's | |
| `p: u8`, `p: i8`, `p: u16_be`, `p: u16_le`, ... `p: i64_le` | 1 to 8 | what the method of `Bytes` of that name reads (section 11), with its type: `len: u16_be` is a `UInt16` |
| `p: u24_be`, `p: u24_le` | 3 | a `UInt32` |
| `p: bytes(size)` | `size` | a `Bytes`, which `p` can take apart with a byte pattern of its own |
| `p: Flags`, `p: Head(u16_be)` | the type's | a value of a `bits` type (section 4); one of more than a byte says how its integer is laid out |
| `..`, `..rest` | the others | a `Bytes`; one per pattern, and items may follow it, `bytes[..body, crc: u32_be]` |

- **A pattern that does not fit does not match.** Nothing is read past the end, and no bytes, whatever they are, make a pattern panic.
- **A size** is a whole number: numbers, variables that hold an integer of any type, `+`, `-`, `*` by a number, and parentheses, as in `bytes(len - 4)` and `bytes(16 * count)`. The variables are those around the `match` and the names the pattern binds before the item; for an item after a `..`, those bound before the `..`. It is worked out as an `Int`, not in the variables' types. One that is negative or more than the bytes that are left does not match.
- Parts of a byte are fields of a `bits` type: `bytes[Head { fin: true, opcode, .. }: Head, ..]`.
- A `Bytes` that gets a name, `body` or `rest`, is a new one with a copy of its bytes, as `slice` makes; a part without a name is not copied. When every arm is a byte pattern or `_`, `match buf.slice(at, buf.len()) { ... }` copies nothing either: the patterns read `buf` from `at` on. A loop over the messages in a buffer is best written so:

```
while let bytes[len: u16_be, body: bytes(len), ..] = buf.slice(at, buf.len()) {
    messages.push(body)
    at = at + 2 + len.to_int()
}
```

- Only `bytes[..]` and `bytes[..rest]` match every `Bytes`, so a `match` with other byte patterns needs a `_` or a name.
- `bytes` is no keyword: it is still the function that makes a `Bytes` from a list.

**Struct patterns.** `Point { x: 0, y }` matches a `Point` whose `x` is `0`, binding its `y`. Each field is `name: pattern`, or `name` alone for `name: name`, which binds the field to a variable of its own name. Every field must be named (E0206), unless the pattern ends with `..`, which matches any value of the fields left out: `Point { x: 0, .. }`. In another module than the struct's, `..` is needed when the struct has private fields or may gain some (section 18). `..` comes last, once. A field named twice is E0106, one the struct does not have E0103 (only the struct's own fields: one promoted from an embedded struct is matched through the embedded field, `Admin { User: User { name, .. }, .. }`), and an enum's or an unknown name E0102. They nest like the other patterns, `Line { from: Point { x, .. }, to }`, and a struct of another module is named as in a type, `geo.Point { x, .. }`. A struct has one shape, so for exhaustiveness its fields are checked like a tuple's items: `Point { x: 0, .. }` and `Point { x: _, .. }` together cover every `Point`.

**As-patterns.** `p as name` matches what `p` matches and binds the whole value to `name` too, next to the names `p` binds: `Some(Point { x, .. } as p) => p.y + x`, `[first, ..] as all => all.len()`. `as` takes in everything before it: `A | B as x` is `(A | B) as x`, binding `x` whichever alternative matched; to name one alternative, use parentheses, `(A as x) | B`, and then every alternative must bind `x` (E0210). `as _` is E0003; leave it out. The name is written after the pattern, as in OCaml, F# and Python, rather than with a sign before it.

`let` and `for` unpack names, `_`, and tuples and struct patterns of those, as deep as they go (`let (a, b) = pair`, `let Line { from: Point { x, .. }, .. } = l`, `for Todo { id, title, .. } in todos`); table tests unpack tuples only. A struct pattern there is checked as in a `match`: the value must be that struct (E0201), each field must exist (E0103), and every field is named unless the pattern ends in `..` (E0206). The other patterns, which can fail to match, need a `match`. `let [a, b] = xs` says so (E0003): a list can have any length, so it is taken apart with `match`.

An arm can have a guard, `if cond` after the pattern, as in a `select`: the arm applies only when its pattern matches **and** the guard is true, otherwise matching goes on with the next arm. The guard sees the pattern's bindings and must be a `Bool` (E0201). Guards run in order, only until an arm applies.

```
match order {
    Some(o) if o.total > 1000 => "large",
    Some(o) if o.paid => "paid",
    Some(_) => "open",
    None => "none",
}
```

A guarded arm counts for nothing when checking that a `match` is exhaustive, since its guard may be false: above, `Some(_)` is still needed.

Arms are separated by `,` or a newline. An arm's body is an expression, so a statement such as an assignment needs a block: `None => { more = false },`. Patterns nest: `Err(Failed(msg))`, `Some(Some(n))`. A `match` must be exhaustive (E0204); the error comes with an auto-fix that adds the missing arms, each `todo()` (section 5, Calls), so that warning W0008 lists the ones still to be written. An enum of another module that may gain variants also needs an arm for those, `_` or a name (section 18). Matching on `Int` or `Str` needs a `_` or binding arm. Tuples are checked column by column, so `(true, _)` and `(false, _)` together are exhaustive; an or-pattern covers what its alternatives cover; lists are checked by length, so `[]` and `[_, ..]` together are exhaustive, and so are `[]`, `[x]` and `[x, y, ..rest]`; a struct pattern is checked field by field, and `p as name` covers what `p` covers.

An arm that can never match, because the unguarded arms before it already match everything it would, is reported with a warning (W0002), and so is an alternative of an or-pattern that the arms and alternatives before it cover: in `A | B => 1, B => 2` the second arm never runs.

## 8. Value semantics

Every value behaves as if it were copied on assignment, on passing and on capture. No two variables ever observe each other's mutations:

```
let mut a = [1]
let b = a
a.push(2)      // a is [1, 2], b is still [1]
```

A `mut` parameter (section 4) does not share a value. It lets one call change one place that the caller names with `mut`, `roll(mut seed)`, and nothing else can reach that place during the call: closures and tasks hold copies. Storing the parameter, returning it, capturing it or sending it takes a copy, as for any variable, so Limen has no stored references. Natively the callee writes to the caller's place directly, so a value held once, such as a list pushed to through a `mut` parameter, is changed in place without a copy. `Bytes` is such a value too: `let c = b` then `b[0] = 1` leaves `c` as it was, and a buffer built with `push` in a loop grows in place, doubling its room, so building `n` bytes costs `O(n)`.

The native backend implements this with reference counting and copy-on-write. A value is copied only if it is shared at the moment it is mutated. A value's last use moves it rather than retaining it, so in-place updates are the normal case.

Memory is managed by reference counting, natively, with no garbage collector (`arena.run`, section 19, groups the memory of one piece of work, and changes none of this): a value is freed as soon as the last reference to it goes, and freeing a long chain (a list of a million `Option[Node]`s, lists nested as deep, a chain of `dyn` values) takes constant stack. So do the other walks over a whole value: printing it, comparing it with `==`, ordering it (`<`, `sort`, `min`, `max`), hashing it as a map key and sharing it with another task (sending it on a channel, putting it in a `Shared`, capturing it in a task). Natively each recurses only a few dozen levels and keeps the rest on a list of its own, on the heap, so a value as deep as it is long, such as an enum list built a million `Cons`es deep, cannot overflow a task's stack; the output, the answers and the hashes are the same as a recursive walk's, and `==` and `<` still stop at the first difference. Because values are copied, not shared, a value cannot contain itself, so reference counting frees everything, with one exception: the only things that are shared rather than copied are a `Shared` and a channel (section 10), and through them a cycle can be built: a `Shared[List[fn() -> Int]]` holding a closure that captured that same `Shared`, or a channel whose buffer holds a value that captured the channel. Nothing collects such a cycle, so it stays allocated until the program exits. To avoid one, do not put into a `Shared` or a channel anything that holds that same `Shared` or channel; pass the `Shared` or channel to the code that needs it as a parameter instead of capturing it in a value stored inside it.

## 9. Capabilities

`Root` has fourteen fields, each a capability or, for `chip`, holding them, and one method:

| Field | Type | Granted |
| --- | --- | --- |
| `root.stdout` | `Stdout` | always |
| `root.stderr` | `Stderr` | always |
| `root.stdin` | `Stdin` | always |
| `root.clock` | `Clock` | always |
| `root.signals` | `Signals` | always: being told to stop (section 10) |
| `root.rand` | `Rand` | always: the operating system's secure generator; `--seed N` makes the numbers repeatable instead, the same in both backends (`bytes` included) |
| `root.env` | `Env` | only with `--grant env=NAME` (repeatable) or `--grant env=*`; other variables read as `None` |
| `root.net` | `Net` | only with `--grant net=HOST[:PORT]` (repeatable); HOST is a host, `*.example.com` for the names that end so, `10.42.0.0/16` for the addresses in that range, or `*` for any; with `/udp` after it, for UDP (section 10) |
| `root.fs` | `Fs` | only with `--grant fs=DIR` or `--grant fs=DIR:ro`, or with `--grant fs=args` or `--grant fs=args:ro` for the files the command line names (below) |
| `root.folder(name)` | `Fs` | another directory, only with `--grant folder=NAME=DIR` or `--grant folder=NAME=DIR:ro` (repeatable, each `NAME` once), for a program whose user opens several or a program it starts reads (with `exec`, nothing in one is started unless a grant names it) |
| `root.listen` | `Listen` | only with `--grant listen=HOST[:PORT]` (repeatable), a range of addresses, or `*` for any address; with `/udp` after it, for UDP (section 10) |
| `root.exec` | `Exec` | only with `--grant exec=PROGRAM` (repeatable), `--grant 'exec=PROGRAM ARGS\|ARGS...'` (that program with arguments starting with one of those, below) or `--grant exec=*` |
| `root.foreign` | `Foreign` | only with `--grant foreign=LIB` (repeatable, or several at once: `foreign=z,sqlite3`) or `--grant foreign=*`: calls into C libraries |
| `root.ui` | `Ui` | windows on the desktop, only with `--grant ui=window`, files and folders its user picks in a dialog, only with `--grant ui=files`, those folders again in a later run, only with `--grant ui=recent`, and the clipboard, only with `--grant ui=clipboard`: the `ui` module (section 19) |
| `root.chip` | the program's `chip` | on a microcontroller, always: its devices (section 4, Devices); elsewhere E0169 |

`root.args()` is the `List[Str]` of command-line arguments after `--`: `limen run app.lmn -- a b`. A program with grants built in (section 17) has its whole command line there.

Grants can also be written once in the `[grants]` table of the program's limen.toml (section 18), so they are not retyped every run. `limen run` applies them first and the `--grant` flags add to them; a `--grant fs=...` flag replaces the fs grant, since there is only one, and a `--grant folder=NAME=...` the folder of that name. A binary from `limen build` reads only its flags, unless it was built with grants of its own (`limen build --grant`, section 17).

**The files the command line names.** `fs=args` is for command-line tools: `root.fs` then holds the files that are arguments of the program, and nothing else. A path is one of the arguments, letter for letter, so absolute paths and `..` work, since whoever typed them named the file:

- `read`, `read_at`, `write`, `append`, `info`, `exists` and `is_dir` work on those files; `fs=args:ro` refuses the two that write. Everything else (`list`, `remove`, `rename`, `copy`, `touch`, ...) is `Err(Denied(...))`, as is any path that is no argument.
- A directory is never granted, since `.` is a common argument: `is_dir` says it is one, and nothing in it can be read. Nor is a file created: an argument that names no file `does not exist`.
- The files are opened once, as the program starts, before the operating-system sandbox (below) shuts, so C code cannot reach any other either. A file put in the place of one later is not seen.
- A path inside an argument (`--file=x.json`) is not one. An argument that is not meant as a file but names one (`data` in the working directory) grants it.
- A directory of the name `args` is `fs=./args`.

An ungranted `Net`, `Fs`, `Listen` or `Exec` still exists, but every operation on it returns `Err(Denied(...))`. An ungranted `Foreign` exists too; calling a foreign function through it panics (`foreign.allows(lib)` checks first). `Listener` and `Conn` are capabilities too: you get them from `Listen.on`, `Listener.accept` and `Net.connect`. So are `UdpConn`, `UdpListener` and `UdpPeer`, which come from `Net.udp`, `Listen.udp` and a received datagram.

The rules:

1. Programs cannot create capabilities. They come only from `root`.
2. Attenuation only narrows. `net.only(host)` returns a `Net` limited to that host, or to what an entry like `*.svc:443` names, and it is empty if you didn't hold all of that. `fs.under(dir)` limits to a subdirectory; `fs.read_only()` removes writing. `exec.only(program)` limits `Exec` to one program (keeping any argument prefixes it was limited to), and `exec.only_args(program, prefixes)` to that program with arguments starting with one of `prefixes` (below); `foreign.only(lib)` limits `Foreign` to one library.
3. There is no ambient I/O. Using `print`, `open`, `fetch` and similar names is error E0302, which explains the capability to use instead.
4. A function whose parameters hold no capability (not even through a struct or enum field, below), no function type (also not through a field) and no channel, `Atomic` or `Shared` is **pure**: it can only compute (and panic). What a channel carries counts like what a list holds: a function taking `Chan[Stdout]` takes `Stdout`. `limen caps FILE` lists each function's authority, and says `shares state` (`shares state, runs callbacks`; `"shares": true` in `--json`) for one that holds no capability but takes a channel, `Atomic` or `Shared`, even in a list, an option or a tuple. Section 14 says what the compiler does with pure calls. It never runs them in parallel on its own: concurrency stays visible and cancellable in a `group`, where you write it. A `mut` parameter (section 4) does not by itself make a function impure: what it changes is the place the caller marked `mut`, as visible at the call as a returned value is.

   A function that would be pure but for parameters of function type is **pure if they are**, when all it does with them is call them or pass them on, as they are, to a function that is itself pure if they are: `fn my_map(xs: List[Int], f: fn(Int) -> Int) -> List[Int]` that only calls `f(x)`. A call of it is then a pure call when the functions it is given are pure: `my_map(xs, |x| x * 2)` is, `my_map(xs, |x| { out.print("{x}"); x })` is not. Storing such a parameter (in a list, a struct, a map), returning it, capturing it in a closure, sending it on a channel or running it as a task makes the function only "pure itself": its calls are never treated as pure. `limen caps` says `pure if f is` (`pure if f and g are`; `"pure_if": ["f", "g"]` in `--json`), and `pure itself, runs callbacks` for the others. So does a function with a `mut` parameter of function type, which may replace the caller's function. A parameter whose type holds a function through its fields, such as `Handlers { on_get: fn(Str) -> Str }`, is not a function parameter in this sense: a function taking one is only pure itself, and `limen caps` names the field, `pure itself, runs callbacks (via Handlers.on_get)`. A bound on a type parameter (`[T: Named]`) still counts as running callbacks, and the authority its methods reach counts as the function's own: in `fn f[T: Giver](x: T)`, where `interface Giver { fn give(self) -> Stdout }`, `x.give()` is a `Stdout`, so `f` takes `Stdout` (`limen caps` shows `Stdout (via Giver.give)`), and so does a capability a bound method passes to a callback, `fn take(self, f: fn(Fs))`. This goes through bounds of bounds: the interface of a `dyn` type written in a bound method's signature, anywhere in its parameter or result types (`fn get(self) -> dyn Inner`, `fn make(self) -> fn() -> dyn Taker`), bounds the value inside, so its methods count too, to any depth, and `limen caps` names each method on the way, `Stdout (via Outer.get, Inner.give)`. The outermost `dyn` is followed first, so in `fn get(self) -> dyn Box[dyn Leaf]` the path goes through `Box`'s methods, `Outer.get, Box.open, Leaf.dial`. Each interface's methods are walked once, whatever its arguments, so an interface that mentions itself, `interface Node { fn next(self) -> dyn Node }`, or grows its own arguments, `dyn Grow[Option[T]]`, does not make the walk endless; a capability in the arguments of a later mention (`dyn Grow[Stdout]`) still counts, through the method that mentions it. Only types written in a bound method's signature are followed: a `dyn` field of a struct such a method returns is not.
5. Enforcement at runtime:
   - `Net`: http and https URLs only, host allowlist, redirects not followed. `Net.connect` and `Net.connect_tls` use the same allowlist. TLS certificates are always verified (section 10).
   - `Exec`: the program name must match a grant exactly (`git` and `/usr/bin/git` are different grants), or the grant is `*`. Arguments are passed as a list, never through a shell. The child gets `/dev/null` as stdin (a pipe with `start`, section 10), the working directory, `PATH`, and only the environment variables granted with `--grant env=`. A program name without `/` is looked up in `PATH`, as a shell would. Granting a program grants everything that program can do with any arguments, so `exec=sh` is as good as every other grant, unless the grant limits the arguments.
   - `Exec` argument prefixes: `--grant 'exec=git status|log|remote -v'` (or `exec.only_args("git", ["status", "log", "remote -v"])`) allows `git` only when its arguments start with one of the prefixes, compared word for word from the first argument: `git status --short` and `git remote -v` run, `git config core.sshCommand ...`, `git -c x=y status`, `git --upload-pack=... status`, `git statusx` and `git` alone are `Err(Denied("exec: `git` is not granted with these arguments"))`. A prefix is one or more words separated by spaces (so a word with a space in it cannot be part of one); no patterns, no shell. What follows a prefix is not checked, so grant the narrowest prefix that does the job: `git fetch` still takes `--upload-pack`. Narrowing keeps only what is held: `only_args` keeps the prefixes that start with one already granted (`"status --short"` under `status`), `only(program)` keeps the program's prefixes, and a grant of `*` cannot have prefixes. Exec has no knobs for the child's environment or directory beyond these, so there is nothing else to narrow.
   - `Listen`: binding is allowed only for granted `host` or `host:port` entries, with or without TLS.
   - `Fs`: paths are relative to the granted directory; absolute paths, `..` escapes and symlinks pointing outside are refused. That holds for both ends of a `rename` or a `copy`, and a read-only `Fs` refuses them, as it refuses every write (`touch` and `set_executable` too). A symbolic link that stays inside is followed (`remove` and `rename` act on the link itself, and `remove` takes one that points outside too, `make_dir` does not follow it, `copy` replaces a link at `to` rather than writing through it, `touch` and `set_executable` follow it as `write` does, and `read_link` reads its text, wherever it points). Each operation walks its path one name at a time from the directory the `Fs` holds, through directory descriptors, reading each link itself rather than letting the operating system follow it, so a directory swapped for a link while the operation runs (by another task's `rename`, say) cannot lead it outside; there is no gap between a check and the use of the file. A path containing a NUL byte is `Err(Failed("fs: the path contains a NUL byte"))` (`exists` and `is_dir` are `false`, and `under` gives an `Fs` with nothing granted), and reading a directory is an error, in both backends.
   - `Foreign`: a call checks that the function's library is on the `Foreign` value's list (or the list holds `*`). C code runs with the whole process's authority, so granting a library grants everything that library can do; see below.

### Revocation

Authority can be lent and taken back. `x.revocable()`, on a `Net`, `Fs`, `Listen`, `Exec`, `Env` or `Foreign`, returns a copy of `x` and a `Revoker`, the switch that withdraws it:

```
let (fs2, off) = root.fs.revocable()
plugin.run(fs2.under("plugin"))     // the plugin may keep it, in a task too
off.revoke()                        // from here on, fs2 and everything made from it are dead
```

- `off.revoke()` withdraws the copy at once, and everything narrowed from it (`under`, `read_only`, `only`, `only_args`, `trusting`, `presenting`), in every task that holds it. Revoking twice does nothing; `off.is_revoked()` says whether it is revoked, its own switch or one it was made under.
- After that, an operation with a `Result` gives `Err(Denied("fs: revoked"))` (`net:`, `listen:`, `exec:`); `Fs.exists` and `is_dir` give `false`, `is_read_only` gives `true`; `Env.get` gives `None`, as for a variable that is not granted; `Foreign.allows` gives `false`, and a foreign call or `foreign.copy` through it panics with `foreign: revoked`, as a call into an ungranted library does. Nothing a revoked capability did before is undone.
- The `Listener`s and `Conn`s obtained through it (`on`, `accept`, `connect`, `connect_tls`) are closed when it is revoked, as `close()` closes them: a task waiting in `accept` or `read` wakes with `Err(Failed("listener is closed"))` or `"connection is closed"`, and so does every later use. `UdpConn`s and `UdpListener`s are closed the same way (`"socket is closed"`), and a closed listener's `UdpPeer`s no longer send. The input and output of a `Process` it started are closed too, and `read`, `read_full` and `write` give `Err(Denied("exec: revoked"))`.
- A revocable capability can be made revocable again: revoking the outer switch withdraws the inner copy too, not the other way round.
- `Revoker` is a capability: a function taking one is not pure, and it has no equality, cannot be a map key or `dyn`, and prints as `<Revoker>`. No grant gives one and none is needed: only `revocable()` makes one, and it can only take authority away, so a dependency may take a `Revoker` whatever its `caps` say. `Stdout`, `Stderr`, `Stdin`, `Clock` and `Rand` are not revocable: they are always granted and their operations have no way to fail.

The same in both backends: natively the switch is shared by the threads whose tasks hold the copy, and an operation checks it as it starts, so one already in progress when the switch goes off finishes (a socket's is cut short by the close).

### Capabilities in structs and enums

A struct field or an enum payload can be a capability, so authority that travels together can be bundled:

```
struct Client {
    net: Net,
    base: Str,
}

fn fetch(c: Client, path: Str) -> Result[Str, IoError] {
    Ok(c.net.get(c.base + path)?.body)
}
```

A type **holds** a capability when it contains one: written in it (`Net`, `List[Net]`, `Box[Net]`), or reached through the fields and payloads of the structs and enums in it, however deeply and through lists, maps, options and type arguments (`struct App { client: Client }` holds `Net`). The compiler works this out once per type, recursive types included, and every rule about authority looks through it:

- A function taking `c: Client` takes `Net`. `limen caps` says where it comes from, `Net (via Client.net)` (a path through fields, with an enum payload named by its variant, `Sink.ToOut`), and the `--json` output has a `"via"` object mapping each such capability to its path. A capability also written in a parameter's type has no `via`.
- Such a function is never pure, so the compiler never reuses or keeps its calls (section 14), and a closure that captures such a value is not fused into a pipeline.
- A dependency taking a `Client` is checked against its `caps` like one taking a `Net` (E0320): authority cannot cross into a dependency inside a struct, nor on a channel (`Chan[Stdout]`), nor through the methods of a type parameter's bound, or of the `dyn` interfaces those methods mention (rule 4; the note names each method, `through Giver.give` or `through Outer.get, Inner.give`). Nor can it be handed over after the call, or behind an interface:
  - A closure a dependency writes counts like a function of its: `fn handler() -> fn(Fs) -> Str { |fs| ... }` needs `fs`, whether it returns the closure, stores it or passes it on ("a closure `dep.handler` makes takes `Fs`"). So does a function that returns a channel or a `Shared` that holds a capability, which another task or a closure of its could take it from.
  - A type holding a capability, given to a type parameter that has a bound, is one the dependency uses by calling the bound's methods: with `fn save[W: Writes](w: W)`, the call `dep.save(root.fs)` needs `fs` ("`dep.save` is given `Fs` as its `W: dep.Writes`", at the call), through generic functions of your own too. A type parameter without a bound needs nothing: a value of it can only be kept and passed on.
  - What you write passes freely, since it does only what you wrote: a closure of yours that uses `root.fs`, and a type of yours with the bound's methods written in your own package. A method that such a type gets by embedding another package's struct is not yours.
  - `limen caps` lists what a function can be handed later after the rest, `pure, later takes Fs` (`"later": ["Fs"]` in `--json`).
- A value holding a capability cannot become `dyn` (E0112), cannot be a map key (E0113) and cannot be compared with `==` or `!=` (E0201): capabilities have no equality, and neither does a value holding one. The built-ins that compare values refuse it the same way (E0201, naming the built-in and the path): `contains` on lists and arrays, `sort`, `chunk_by`'s keys, `list.index_of` and `assert_eq`; those bounded by `Ordered` or `Key` (`min`, `max`, `min_by`, `max_by`, `sort_by`, `distinct`, `distinct_by`, `group_by`, `count_by`, `tally`) refuse it as a type without order or a key (E0111). Compare something it holds that is not a capability instead, `xs.any(|x| x.name == name)`. Use a bounded type parameter, `[T: Named]`, to reach its methods through an interface.
- Generic functions are held to the same rule where they are used. The compiler finds which type parameters each generic function compares: with `==` or `!=`, with the built-ins above, or by passing them on to another generic function that compares them (`fn same[U](a: U, b: U) -> Bool { eq([a], [b]) }` compares `U`). A use that gives such a parameter a type without equality, one holding a capability, a function, a channel or a `dyn` value, is E0201, naming the function, the parameter and the path: "`eq` compares values of `T`, and `Logger` holds capability `Stdout` through `Logger.out`". A parameter bounded by `Ordered` or `Key` is refused by its bound instead (E0111).
- It is an ordinary value otherwise: built with a literal, updated with `with`, kept in lists and maps, matched, passed to tasks (each task gets its own copy; capabilities are shared safely between threads). It prints with its capabilities as `<Net>`, which cannot be turned back into one.

Rule 1 still holds: a struct cannot make a capability, only carry one it was given.

### Foreign functions (C)

A `foreign` block declares functions of a C library. Each has a signature and no body:

```
foreign "sqlite3" {
    fn sqlite3_libversion() -> Str
    fn sqlite3_open_v2(path: Str, db: Out[Handle], flags: Int32, vfs: Int) -> Int32
    pub fn sqlite3_close_v2(db: Handle) -> Int32
}
```

Like any function, one can have `requires` and `ensures` under its signature (Contracts, section 4). Calling one takes a `Foreign` capability first, then the other arguments: `sqlite3_libversion(root.foreign)`. Each call checks that the `Foreign` value grants the library (`--grant foreign=sqlite3`), and panics if not. So C is reachable only from code that was handed `Foreign`, `limen caps` lists such functions, and a package dependency can use a foreign block only if the program names it in `[trust] foreign = [...]` in limen.toml (section 18). The library name is the `-l` name: `foreign "sqlite3"` links `-lsqlite3`; `foreign "c"` is the C library itself, which is always there. The function name is the C symbol, unless the declaration names another after its signature: `fn print_int(format: Str, ..., n: Int) -> Int32 = "printf"`. Declarations are one per line; `pub fn` exports one from a module.

**Per library.** A `Foreign` grants a list of libraries, and narrows like the other capabilities: `root.foreign.only("z")` grants only `z` (and nothing if it did not hold `z`), so a function handed it can call the functions of `foreign "z"` blocks and of no other library. A foreign function belongs to its block's library, so where the checker can see what a `Foreign` was narrowed to, a call of another library's function is refused when compiling (E0333): `let z = root.foreign.only("z")` and then `sqlite3_open_v2(z, ...)`, or the same with `root.foreign.only("z")` written in the call. A variable bound with `let` (not `let mut`) keeps what it was narrowed to; a parameter, a field or a reassigned variable is checked at the call, as before. `limen caps` lists the libraries each function reaches with its `Foreign`, `Foreign (z, sqlite3)` (`"libs"` in `--json`): its own library for a foreign function, and for any other the libraries of the functions it uses that take a `Foreign`, however deep. A function that only copies memory (`foreign.copy`) shows `Foreign` alone.

The types that cross the boundary:

| Limen | C | Notes |
| --- | --- | --- |
| `Int` (`Int64`) | `int64_t` | |
| `Int8`, `Int16`, `Int32` | `int8_t`, `int16_t`, `int32_t` (C `int`) | the Limen types of the same width (section 3): an `Int` argument is converted by the caller (`n.to_int32()`), and a literal must fit |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `uint8_t` to `uint64_t` | the same, unsigned |
| `Float` | `double` | |
| `Float32` | `float` | after `...`, it goes as `double`, as C's promotions have it |
| `Bool` | `int` | 0 is `false`; any other value is `true` |
| `Str` | `const char *` | the string's bytes followed by a NUL; pass the length yourself if C wants it (`s.len()`) |
| `Bytes` | `const void *` | the bytes; pass the length yourself |
| `mut b: Bytes` | `void *` | a buffer C may write into: its `b.len()` bytes, which C must not go past; size it first with `bytes_of(0, n)` (below) |
| `Handle` | `void *` | an opaque pointer, `Handle { addr: Int }` in Limen; `addr == 0` is NULL |
| `Out[T]` | `T *` | an out-parameter of an integer type, `Float` or `Handle`: C writes it, Limen returns it |
| `mut p: T` | `T *` | an in-out parameter of an integer type, `Float`, `Bool`, `Handle` or a C struct: C reads it and may write it, and the caller's place gets what C left (below) |
| a C struct | `struct { ... }` | declared in the foreign block, passed and returned by value (below) |
| `fn(A, B) -> R` | a pointer to a function | a callback: a top-level Limen function C calls during the call (below) |

The result is one of the same types (not `Bytes`: C gives no length) or nothing. A `Str` result is copied from a NUL-terminated C string at once (NULL gives `""`); C keeps ownership of the original. `Out` parameters are not passed by the caller: they come back after the result, so `sqlite3_open_v2` above has the Limen type `fn(Foreign, Str, Int, Int) -> (Int, Handle)`, called as `let (rc, db) = sqlite3_open_v2(f, path, flags, 0)`. A function with no result and one `Out` returns that value alone.

**In-out parameters.** A `mut` parameter is one C reads and may change, where an `Out` is one C only writes. The call passes it `mut place`, among the other arguments, as for any `mut` parameter (section 4):

```
foreign "c" {
    fn frexp(x: Float, mut exp: Int32) -> Float
}

let mut e: Int32 = 0
let m = frexp(f, 8.0, mut e)     // m = 0.5, e = 4
```

The place's value is copied into a C temporary, C gets the temporary's address, and the place gets the temporary's value when C returns. The place has the parameter's type exactly (E0201). Its type is an integer type, `Float`, `Bool`, `Handle`, `Bytes` or a C struct (E0330), not `Str`, and it goes before `...`.

A `mut` parameter of type `Bytes` is a buffer for C to fill, as `read(2)` or `snprintf` fill one. It is not copied into a temporary: the place's bytes are made its own first (copied if they are shared, as for any change), and C gets a pointer to them, valid for the call. C may write any of the `len()` bytes but cannot change the length, so the caller sizes the buffer and keeps the count C returns:

```
foreign "c" {
    fn read(fd: Int32, mut buf: Bytes, n: Int) -> Int
}

let mut buf = bytes_of(0, 4096)
let got = read(f, 0, mut buf, buf.len())
buf.truncate(got.max(0))
```

In a blocking call (below) the buffer is kept alive for C until the call ends, even if the task is cancelled, and the place shares it afterwards, so the next change copies it. A callback, plain or `Kept`, cannot take a `mut` parameter (E0330): C would have to pass a pointer into memory it owns.

**Variadic functions.** C cannot tell what a variadic function was passed, so a declaration fixes it: the parameters before `...` are the C function's own, and the ones after it are the variadic arguments this declaration passes. A C function called with several shapes gets one declaration per shape, each with its own Limen name:

```
foreign "c" {
    fn snprintf(buf: Handle, size: Int, format: Str, ..., n: Int32, x: Float) -> Int32
    fn format_int(buf: Handle, size: Int, format: Str, ..., n: Int) -> Int32 = "snprintf"
}
```

C's default promotions apply to the arguments after `...`: `Int8`, `Int16`, `Int32`, `UInt8`, `UInt16` and `Bool` go as `int`, `UInt32` as `unsigned int`, `Float` as `double`, `Int` as `int64_t` (`%lld`, not `%d`) and `UInt64` as `uint64_t` (`%llu`). Before `...` come 1 to 6 integer-like parameters (no `Float` or struct), after it at most 8 of an integer type, `Float`, `Bool`, `Str`, `Bytes` and `Handle`; a variadic function does not return a struct.

**Structs by value.** A `struct` in a foreign block is a C struct, with fields of an integer type, `Float`, `Bool` and `Handle` (C's `int64_t`, `int8_t` to `int32_t`, `uint8_t` to `uint64_t`, `double`, `int` and `void *`) laid out as C lays them out, 1 to 8 of them. To Limen it is an ordinary struct of the module, each field of its own type: built with `Div { quot: 1, rem: 0 }`, printed, compared and passed around like any other, and exported with `pub struct`. A foreign function takes and returns it by value:

```
foreign "c" {
    struct Div { quot: Int32, rem: Int32 }
    fn div(a: Int32, b: Int32) -> Div
}
```

Only structs declared in a foreign block cross to C; a struct holds no `Str`, `Bytes` or other struct.

**Blocking calls.** A C call runs on the thread of the task that makes it, so a call that takes long (a query, a file, a lock, a sleep) holds that thread up: natively it is one of the worker threads that run every task. A declaration marked `blocking` runs elsewhere:

```
foreign "sqlite3" {
    blocking fn sqlite3_step(stmt: Handle) -> Int32
    fn sqlite3_column_int64(stmt: Handle, i: Int32) -> Int
}
```

- Natively a blocking call runs on a thread of the blocking-call pool while its task waits, parked like a task waiting on a socket, so other tasks keep running. The pool starts a thread whenever a call finds none free, up to `LIMEN_BLOCKING_THREADS` (64 by default); past that, calls wait their turn. Blocking calls that wait on each other through C (64 reads whose writers are queued behind them), or 64 abandoned calls that never return, can use up the pool.
- A call that returns quickly still crosses to another thread and back: about half a microsecond natively (both sides watch for each other for a few tens of microseconds before sleeping), against a nanosecond or two for an ordinary call. So `blocking` is for calls that can take long, and is not the default: most C functions (`strlen`, `abs`, a getter) are short, and run on the task's thread.
- Cancellation (section 10): a task cancelled while its blocking call is in C stops waiting and unwinds at once. The call goes on in the background and its results are dropped when it returns; the strings and bytes it was lent stay alive until then (C never sees freed memory), and an out-parameter is written into memory that is freed afterwards. So is a `mut` parameter's temporary: the caller's place is not written, and keeps the value it had before the call. A `Handle` the abandoned call returns is lost, as is any C memory nobody frees. A blocking call made while a cancellation is unwinding the task (in a `defer`) is waited for to the end, like the rest of that deferred code.
- A blocking function cannot take a callback (E0330): C may call a callback only during the call, on the calling task's own thread. Inside a callback from C, a blocking call runs on the spot, since the task cannot park there.
- Everything else is as for any foreign function: the grant check, the types, the ownership rules, and C's own thread-safety rules, since the call may run on a different thread each time (most libraries allow that; one whose functions must all run on one thread cannot be declared blocking).

**Callbacks.** A parameter of a function type, made of boundary types, is a pointer to a function that C calls:

```
foreign "c" {
    fn qsort(base: Handle, n: Int, size: Int, compare: fn(Handle, Handle) -> Int32)
}

fn by_byte(f: Foreign, a: Handle, b: Handle) -> Int32 {
    (f.copy(a, 1)[0] - f.copy(b, 1)[0]).to_int32()
}

qsort(f, buf, n, 1, by_byte)
```

- The argument is a top-level function, named (E0332): C calls it with its arguments alone, so it has nowhere to keep a closure's captured values. A callback may take a `Foreign` first, before what C passes: it gets the Foreign value the foreign call was given, so it can read C memory and call C. It has no other capability.
- Its parameters are of an integer type, `Float`, `Bool`, `Str` and `Handle` (at most 8 integer-like and 8 `Float`); a `Str` is copied from the NUL-terminated C string. It returns one of those but `Str`, or `()`. The function's types are the declaration's exactly: a callback for `fn(Handle, Handle) -> Int32` returns an `Int32`.
- C may call it only during the foreign call that was given it, and on the same thread. If C keeps the pointer and calls it after the call returns, or from another thread, the behaviour is undefined (both backends stop the program where they can tell). For a callback C keeps, use `Kept` (below).
- Nothing unwinds through C's frames. A panic in a callback ends the program with `panic: in a callback from C: ...`, past every `catch` and task boundary, and so does waiting in one (on a group, a channel, a timer or input), which would leave C's frames on a task that moves.
- A callback can make foreign calls with callbacks of their own.

**Kept callbacks.** A library that calls back on its own schedule (a timer, an event loop, a thread it starts) keeps the pointer and calls it later, perhaps from a thread of its own, where no Limen code can run. A parameter `Kept[fn(A, B)]` is such a pointer, and its argument is a channel: each call from C sends its arguments on it, and a task receives them as any other message.

```
foreign "c" {
    fn pthread_create(thread: Out[Handle], attr: Handle, start: Kept[fn(Handle)], arg: Handle) -> Int32
}

let started: Chan[Handle] = channel(0)
let (rc, t) = pthread_create(f, Handle { addr: 0 }, started, Handle { addr: 1 })
let arg = started.recv()                        // Some(Handle { addr: 1 }), from the new thread
```

- The parameters are those of a callback, and it returns nothing (`Kept[fn(...) -> T]` is error E0330): C gets no answer from a channel. The channel carries the one parameter, a tuple of several (`Chan[(Handle, Int)]` for `Kept[fn(Handle, Int32)]`), or `()` for none; a `Str` is copied when C calls.
- A call from C never waits: a task waiting to receive gets the value at once; otherwise it is queued, past the channel's capacity if need be. On a closed channel it is dropped.
- The pointer stays valid for the rest of the program, since C may hold it: the same channel always gives the same pointer, and a program can give C 32 channels at most (more is a panic). While C holds one, a task waiting on it is not a deadlock.

Ownership at the boundary:

- Arguments are lent to C for the duration of the call, never moved. A `Str` or `Bytes` pointer is valid only until the call returns: C must copy what it keeps (SQLite's `SQLITE_TRANSIENT`, a destructor argument of `-1`, does this). A `Handle` that C returns pointing into a Limen string is dangling once that string is freed.
- Memory C allocates belongs to C: free it with the library's own function (`sqlite3_finalize`, `free`). Limen never frees a `Handle`, and the leak check does not see C memory.
- `foreign.copy(p, n)` copies `n` bytes at `p` into new `Bytes`, for results that are a pointer and a length (`sqlite3_column_blob` and `sqlite3_column_bytes`). It reads raw memory, so it needs a `Foreign` that grants at least one library.

`limen gen HEADER.h --lib NAME` writes a foreign block, and the library's constants, from its C header (section 17).

The foreign grant is full trust, and Limen treats it that way:

- Only the program grants it: `--grant foreign=LIB` or `[grants] foreign` in the program's own limen.toml. `limen run` prints a one-line warning whenever it is given, since nothing in Limen bounds what C code does; only the operating-system sandbox (below) still does.
- It does not pass along: a dependency's `caps` cannot include `foreign`. A dependency may declare foreign blocks only when the program names it in `[trust]`, and limen.lock records the C libraries each trusted dependency uses (section 18). Its caps can also name the libraries it may reach, `caps = ["foreign=z"]`: then a foreign block of another library, or a function that reaches one through another dependency's function taking a `Foreign`, is E0320, naming the function and the library.
- `limen check` lists every part of the program that calls C, one line each: the program's own files, trusted dependencies, and trusted standard library modules.
- `limen check` with no FILE checks every `.lmn` file of the project, found as `limen test` with no FILE finds them (section 12), each as its own program: the diagnostics, each said once even when several files reach the module it is in, then `ok (3 files)` and the parts that call C on stdout, or `2 errors, 1 warning in 1 of 3 files` on stderr and status 1. `--json` gives one `{"diagnostics": [...]}` for the whole project.
- `limen check --prove [FILE]` makes every contract that is not shown to hold an error (section 4, Contracts), in FILE or in the whole project, also in functions that are not `@proven`; the standard library and dependencies are left out. It ends `ok (3 files, 41 contracts proven)`. It goes with `--strict` and `--json`.
- `limen check --strict [FILE]`, for CI, runs every check that only finds mistakes and fails on any of them: the checker's warnings and `limen lint`'s rules (L0001 to L0007, for the program's own files) count as errors. It checks FILE, or with none the whole project as `limen check` does, and says the same, with the lints among the warnings: `2 warnings in 1 of 3 files (--strict fails on warnings and lints)`, status 1, or `ok (3 files)`, status 0. `--json` gives the diagnostics, lints included, as `check --json` does. The other half is the quick build: `limen build --dev`, `limen run` and `limen test` print no warnings (they are for `check`, `check --strict`, `lint` and the editor). Types, ownership, capabilities and every error are checked in both: a program with an error is never built. Only the compiler written in Limen has `--strict`, as it has `lint`.
- The standard library calls C only from modules that its manifest, src/std/limen.toml, trusts in the same way (`sql`, whose caps name its one library, `foreign=sqlite3`). Their foreign functions are private to the module and take no `Foreign`, so a program using `sql` grants only an `Fs`; the module is what keeps SQLite inside that grant.

What the capability lets code do: anything the C functions it declares can do, with the program's full authority, outside every other capability's checks. Narrowing a `Foreign` to a library limits which library's declared functions Limen code may call; it does not limit what those functions do once called. C runs in the program's process: a C function of a granted library can read and change any of the program's memory, other libraries' and the runtime's included, call anything linked into the process, and so reach every capability the program holds. Only the operating-system sandbox (below) bounds it, and only to the program's grants as a whole. Limen checks the declared types and the library grant; it cannot check that a declaration matches the C prototype, and a wrong one is undefined behaviour. Keep foreign blocks small, private to a module that wraps them in a safe Limen API (as the `sql` module does), and grant `foreign` only to programs and dependencies you trust.

Limits, the same in both backends: at most 8 integer-like (everything but `Float`, `Out`, `mut` parameters and callbacks included) and 8 `Float` values, each field of a struct by value counting as one; the variadic and callback limits above; structs of 1 to 8 scalar fields, not nested. A foreign function can only be called, not used as a value (E0331): wrap it in a closure. A C call not declared `blocking` holds its worker thread until it returns, like a busy loop; C libraries decide their own thread safety.

Each function is called through its exact prototype (a variadic one through its variadic prototype, a struct through its C declaration, a callback through a generated C function that calls the compiled Limen function) and linked with `-l<lib>` (a library outside the C compiler's default paths is found through `LIBRARY_PATH`). A missing library or symbol is therefore a link error, before the program runs. A program loads every library it declares when it starts (running the library's initialisers, as any linked library does), granted or not; a call into an ungranted library panics before it reaches the library.

### The operating-system sandbox

Limen's checks cover Limen code. To cover everything else in the process (C called through `foreign`, and any bug in the runtime), every program also runs in an operating-system sandbox built from its grants. It is on by default, in both backends: `limen run` enters it once the program is loaded (and its granted C libraries with it), and a native binary enters it at startup, before any thread starts. `--no-sandbox` (on `limen run`, or on a built binary) turns it off; it is for debugging, not for production.

What the kernel enforces:

| | Allowed |
| --- | --- |
| Writing files | under the `Fs` directory and those of the `folder` grants, but the read-only ones; the temporary directory if `Exec` is granted (Exec keeps a child's stderr there): `TMPDIR`, else on macOS the user's own, else `/tmp`; on macOS with `Exec` the user's own temporary directory (`getconf DARWIN_USER_TEMP_DIR`) too, where `xcrun` and `clang` keep their files whatever `TMPDIR` says, and nothing in it is started; `/dev/null` and the terminal |
| Reading files | under the `Fs` directory and those of the `folder` grants; system locations (`/usr`, `/System`, `/Library`, `/etc`, `/dev`, Homebrew's prefix, ...: libraries, time zones, TLS certificates); the program's own file, when it uses `inspect` (section 19); the temporary directory with `Exec`. Not home directories, other users' files or anything else |
| Network | nothing unless `Net` or `Listen` is granted; then TCP and UDP by port, each by its own entries: connecting (or sending) to the ports the `net` entries name, or to any if one names none, and binding the ports the `listen` entries name, or any if one names none. So a program with only `/udp` grants has no TCP, and the other way around. Two things open more: `Exec` opens every TCP port, since a program it starts reaches hosts of its own, and a `/udp` entry of `listen` lets UDP be sent to any port (a listener answers whoever it hears from). The kernel sees ports, not hosts. On Linux this takes kernel 6.7 for TCP and 7.2 for UDP, and a program with `Net` or `Listen` may then also reach port 53, since the C library looks names up itself; on an older kernel every port is open. Where it checks TCP, Multipath TCP sockets, which it does not check, are refused, and io_uring with them. On macOS a `listen` entry with port 0 lets the process bind any port |
| Starting programs | only if `Exec` is granted, and then (unless it is granted `*`) only the granted programs' files, resolved through `PATH` when the process starts, and programs in system locations (`/usr`, `/bin`, `/sbin`, `/System`, `/Library`, Homebrew's prefix, `/Applications/Xcode.app` and the developer directory the C compiler comes from, as `DEVELOPER_DIR` or `xcode-select` names it: the whole app bundle it is in, so an Xcode installed under another name (`Xcode-beta.app`) works too, or itself under `/Library/Developer`, and nothing when it is anywhere else; `/usr`, `/bin`, `/sbin`, `/lib`, `/opt` on Linux), which the granted programs may start in turn. Never a file under a directory the program can write (the `Fs` directory and those of the `folder` grants unless they are read-only, and the temporary directory), even when that directory lies inside a system location such as Homebrew's prefix, `/usr/local` or `/opt`, unless a grant names that file: on macOS nothing under those directories starts but the granted programs' own files; on Linux, where rules only add rights, a system location that holds one of those directories (or lies inside one) loses execute as a whole, so only the granted programs' files start from it. When a writable `Fs` directory holds system locations (`fs=/`, as the self-hosted compiler is granted), the OS's own program directories still start programs if only root can change them (`/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`, `/usr/lib`, `/usr/libexec` and the Command Line Tools' `usr/bin` and `usr/libexec` on macOS; `/usr/bin`, `/usr/sbin`, `/usr/lib*`, `/usr/libexec`, `/bin`, `/sbin`, `/lib*` on Linux): the program is not running as root, nor on Linux with a capability that gets past file permissions (`CAP_CHOWN`, `CAP_DAC_OVERRIDE`, `CAP_FOWNER`, `CAP_SYS_ADMIN`); the directory and every directory above it, on its path as named (where a symbolic link must be root's too) and on its real path, are owned by root, writable by neither group nor others nor (through an ACL) the program; no writable directory lies inside it; and when a writable directory holds it, everything inside it is root's and writable by no one else, or it lies on a file system mounted read-only (macOS's sealed system volume). Whatever cannot be checked (an unreadable directory, another file system inside it, more than 50,000 entries) leaves it unsealed. So nothing an admin can rename (Xcode in `/Applications`) starts programs there. A started program inherits the sandbox: it can read system locations (that developer directory too), the `Fs` directory and those of the `folder` grants, and list (not read) the directories above the current one, which shells need |

A program granted `ui=window` that uses the `ui` module gets a little more on Linux: its connection to the Wayland compositor, made before the restriction since a program without `Net` cannot open a socket afterwards, and reading and writing the graphics devices (`/dev/dri`). The desktop's D-Bus services stay out of reach. For screen readers the program starts itself once more before the restriction: that second process stays outside it, runs none of the program's code, holds the connection to the accessibility bus, over which a program could read every other window and press keys in it, and passes on only what being read takes: the program making its own window known, telling of its changes and answering what it is asked (section 19, `ui`). Another one like it reads the desktop's style from its settings service and writes it to the program, and takes nothing from it. On macOS nothing is added. One granted `ui=files` starts itself once more in the same way: that process only shows the file dialogs the program asks for and passes back, opened, the files the user picks. For a folder it passes back, on macOS, a token of the system's that adds that folder to what the program may read and write until it ends. The program can take in such a token but issue none. Linux has no such thing, so there that process also opens, makes, renames and removes files for the program in the folders its user picked, and refuses every other path.

What stays in Limen's own checks, not the kernel's: which hosts `Net` and `Listen` allow, which of the programs in system locations `Exec` may run and with which arguments, which variables `Env` shows, whether `Ui` may use the clipboard, `Fs`'s refusal of `..` and absolute paths (the kernel sees only the resolved file), and everything inside the process: C code with the foreign grant can still read and corrupt the program's own memory, and through it every capability the program holds.

How:

- macOS: a sandbox profile (`sandbox_init`), allowing by default and denying the above. It also refuses Apple events and LaunchServices opens, so the program cannot have another application act for it. Mach services stay reachable, as for every process.
- Linux: Landlock (kernel 5.13 or later) for files, on kernels with Landlock ABI 4 or later for TCP, and with ABI 10 (kernel 7.2) for UDP, plus a seccomp filter that, without `Net` or `Listen`, refuses every socket, Unix ones included (one could reach another program, such as a Docker daemon, and act with its authority), but for a Unix `socketpair`, which connects only to itself, and refuses io_uring, and without `Exec` refuses `execve`; it also refuses x32 system calls. It is tested on x86-64 (kernels 6.12 and 6.18, and Ubuntu 26.04's on every change) and on arm64 (kernel 7.0, and 7.3 for the UDP rules).
- An older Linux kernel enforces less, and only C code can tell: Limen's own checks are the same on every kernel. Before 5.13, or with Landlock turned off, C code can read and write any file the user can. Before 6.2 Landlock does not cover emptying a file, so the seccomp filter refuses what does that without opening it for writing (`truncate`, and `O_TRUNC` in an `open` that is not for writing), with `openat2` and io_uring, whose flags it cannot see. Not when `Exec` is granted: the programs it starts may need them, and C code can then empty any file the user can write. Before 6.7 every TCP port is open once `Net` or `Listen` is granted, and before 7.2 every UDP port. A program granted `foreign` says so on stderr when it starts, all but the last: "limen: warning: this kernel does not hold C code to every grant: it can use any TCP port (Linux 6.7 or later refuses that)".
- A system without a sandbox (another OS, a Linux kernel without Landlock or seccomp filters, an emulator) runs the program without one; on Linux a program granted `foreign` then says so, as above. A sandbox that exists but cannot be entered stops the program with a message naming `--no-sandbox`.
- `limen test` runs native tests in the sandbox too (a test that takes `fs: Fs` gets its temporary directory).

### What this protects against

The person who runs a program is trusted, and so is what they write in the grants. So are the compiler, the runtime, the standard library and the C libraries a program names. What is not trusted is the rest of the program's code, whether a dependency brought it or a tool wrote it, and the data the program reads.

- **Code you did not read.** Write `main` yourself, or read it, since it is handed `root`, and pass each part the narrowest capability it needs: `fetch(root.net.only("api.example.com:443"))`. Code that is not handed a capability cannot use it, whatever it says, and `limen caps` lists what each function takes. The grants bound the whole program, a `main` you did not read included.
- **Hostile data.** Indexes and lengths are checked, memory is safe, and a path or a host that data chooses is still held to the capability it is used with. What the program does with its grants is its own: a program granted `net=*` and a secret can be talked into sending one to the other.
- **C code, and mistakes in the runtime.** Only the operating-system sandbox above holds those, and it sees files, ports and programs, not hosts or variables. Granting `foreign`, or trusting a dependency with it, is trusting that C with everything the program was granted.

Not protected against: using up memory, processor time or disk, unless the program is given limits (below), what can be learned from how long something takes, except where a function says that it takes the same time whatever the secret, another program of the same user, and the machine itself.

### Limits

Grants say what a program may reach. `--limit KIND=VALUE` (repeatable) says how much it may use, for a program nobody has read, such as one an AI agent wrote: `limen run tool.lmn --limit memory=256MB --limit time=10s`.

| Limit | What counts | Written |
| --- | --- | --- |
| `memory` | what the process holds in memory, its tasks' stacks and what is swapped out included | `256MB` (`KB`, `MB`, `GB`, each 1024 of the one before) |
| `time` | time since the program started, waiting included | `10s` (`ms`, `s`, `m`) |
| `tasks` | tasks started and not finished, at one time | `1000` |
| `output` | bytes printed on stdout and stderr together, held ones too (section 10) | `1MB` |
| `disk` | bytes written to files, those later removed or replaced too, and 4 KB for each write, new file, directory and link | `10MB` |

- A program that goes over a limit ends there, with status 124 and a line on stderr that names it: `limen: stopped: the program used more than 256MB of memory (--limit memory=256MB)`. No `catch` or `defer` sees it, and what the program had printed is written first. Of several limits of one kind the lowest holds.
- `tasks`, `output` and `disk` are exact: what would pass the limit does not happen. `memory` and `time` are looked at every 2 ms, so a program can hold somewhat more for a moment. On Linux one with a `memory` limit is also what the system stops first when the machine has no memory left.
- `--without WHAT` (repeatable, or several with commas between) leaves the program without some of what every program has: `stdout`, `stderr`, `stdin`, `clock`, `rand` and `signals`. It ends the same way when it asks for `root.clock`, not when it is built: `limen: stopped: the program asked for root.clock (--without clock)`. A program without `clock` and `rand` depends on its input, its arguments, what it is granted, and the order its tasks run in when it lets that matter.
- Neither goes with an `exec`, `foreign` or `ui` grant: other programs and C code would not be held to them. Without the C compiler a program may need (section 17), `limen run` refuses them rather than interpret it.
- They are not limits on processor time over all cores, nor on what is sent and received over the network. WebAssembly programs and microcontrollers have none.
- `limen build` puts them in a program with its grants (section 17).

### Assembly

`foreign "asm"` declares functions made of the processor's own instructions, for what no library has, such as a microcontroller's `wfi`:

```
foreign "asm" {
    fn wfi()
    fn interrupts_off() = "cpsid i"
    fn primask() -> UInt32 = "mrs %[result], primask"
    fn reverse_bits(v: UInt32) -> UInt32 = "rbit %[result], %[v]"
    fn divide(a: UInt32, b: UInt32, rest: Out[UInt32]) -> UInt32 = "udiv %[result], %[a], %[b]
mls %[rest], %[result], %[b], %[a]"
}
```

- The string after the signature is the assembly, one instruction a line; without one, it is the function's name. `%[v]` is the register the C compiler gave parameter `v`, `%[result]` the one the result is taken from, and `%%` a percent sign. A letter before the bracket asks for another way of writing the register, as in GNU C: `%w[v]` is its 32-bit half on Arm64. A `%[name]` that names nothing, and a result nothing is written to, are E0330.
- Parameters and results are what fits a register: integers, `Bool` and `Handle`. An `Out[T]` is one more result, and a `mut` parameter is read and written in place. On a 32-bit processor an `Int` takes two registers, `%Q[v]` its low half and `%R[v]` its high one.
- The call becomes the instructions themselves, with no call around them. Reads and writes of memory and of registers (section 4, Devices) stay on their side of it. The assembly may change its results' registers, the flags and memory. Any other register it changes it has to put back.
- It is called as C is, with a `Foreign` that allows `asm` (`--grant foreign=asm`, or `foreign = "asm"` in `[grants]`), and a dependency needs `[trust]` for it: an instruction can do anything C can.
- It belongs to one kind of processor. In a program for several, the block goes under `@arch("arm32")` (section 4, Platforms). What the instructions are is checked by the C compiler's assembler, so building such a program always takes a C compiler.

## 10. Concurrency

```
let results = group g {
    for row in rows {
        g.go(|| count_row(row))
    }
}
```

- `group g { body }` runs `body`, in which `g.go(f)` starts `f: fn() -> T` as a task. The group evaluates to a `List[T]` of the task results **in the order the tasks were started**.
- A task whose closure returns `()` runs for its effect and adds nothing to the list, so one group can mix them with tasks that return a value: the list holds the results of the value tasks, which must all have one type. A group of only `()` tasks evaluates to an empty list. To drop a value a task would return, end its body with a statement: `g.go(|| { log(x); })`. The rule is decided by the closure's type as written, so in generic code a task returning `T` always adds an item, even when `T` is `()`. A `()` task that finished without a panic is freed at once, unless its group still holds its output for start order (section 10, below): so a group that runs for ever, such as a server accepting connections, stays the same size.
- Value tasks are for fork-join: each is kept until the group ends. A group that runs for ever uses `()` tasks and sends what it produces on a channel.
- When the block ends, every task has finished. Nothing outlives the group.
- `g` can only be used as `g.go(...)` directly in the body. It cannot be stored, passed, returned, or used inside a closure (E0310).
- The body cannot leave early with `return` or `?` (E0311), and `break` and `continue` cannot target loops outside the group.
- Tasks share data by value, so there are no data races. What they can share and change is only what is made for it: channels, and `Atomic` and `Shared` values (below). A task reaches the world only through capabilities its closure captured. Spawning is not a capability.
- Tasks are lightweight: natively each is a fiber with its own stack (8 MB, reserved but only used as needed, and only once the task starts running, so a task waiting its turn costs a few hundred bytes; `LIMEN_STACK_KB` sets it; `main` gets 1 GB; how many tasks can wait at once is up to the memory, about 8 KB each on Linux with its page tables), scheduled on up to one worker thread per CPU the program may use, each started when there is work for it (those it is allowed to run on and, on Linux, no more than its cgroup's CPU limit rounded up, so a container limited to 1.5 CPUs gets two threads on any machine; `LIMEN_THREADS` overrides this), and a task waiting on a group, a channel, a socket, stdin or `clock.sleep(ms)` parks without blocking a thread. What tasks print comes out in a fixed order (below).
- On Linux, `LIMEN_URING=1` in a program's environment has each worker thread send short writes (up to 2 KB) to plain TCP connections together, in one `io_uring` call, once it has run the tasks that were ready. A server with many connections at a time then usually answers more requests a second. Such a write returns before the system has the data, so an error shows at the connection's next read or write. It is off by default, does nothing for TLS connections, and where the system refuses `io_uring` the writes go out one by one, as without it.
- If every task is waiting and nothing can wake one (no socket and no timer can), the program panics with `all tasks are blocked (deadlock)` instead of hanging.
- A panic in a task ends only that task. The group still waits for the others, then passes the first panic on (section 15).

### par_map

```
let sums = files.par_map(|f| checksum(f))
```

`xs.par_map(f)` is `xs.map(f)` run by tasks on every core: a list of `f(x)` for each item, in the order of `xs`. It is a `group` written for you, so the rules above hold: `f` shares data by value, it may wait, what it prints comes out in the order of the items, and a panic in `f` goes on from `par_map` once every task has finished, the first one in the order of the items when there are several. To stop at a deadline, write the group yourself.

- Each item has a task of its own in a list of up to 256. A longer list is cut into 256 runs of neighbors, one task each, whose items are done one after another: at most 256 calls of `f` are under way at once.
- It pays when `f` takes a few microseconds or more. For less work than that, `map` is often faster, as starting and ending the tasks costs more than they save.
- `f` runs on a task's stack (8 MB), not on `main`'s, and a list of one item or none is mapped where it is.
- It waits, so a closure given to `Shared.update` may not call it (E0312), and a function that calls it is not pure (section 9).
- In `limen eval` and the REPL, which have no tasks, and on a WebAssembly program's or a microcontroller's one thread, it gives the same list without being faster.

### Output order

What a group's tasks print does not depend on how they are scheduled: the group's output reads as if its body ran first and then each task, one after another, in the order they were started.

```
let _ = group g {
    for (name, ms) in [("slow", 50), ("fast", 0)] {
        g.go(|| {
            clock.sleep(ms)
            out.print("{name} done")
        })
    }
    out.print("started")
}
// started
// slow done
// fast done
```

- The body prints directly, like code outside any group. A task's output is held until the body has ended and every task started before it has finished; then what it holds is written, and from then on it prints directly. So the first unfinished task streams while the later ones wait their turn.
- Groups nest: a group inside a task is ordered within that task's output.
- A task stopped by a panic or by its group's deadline still has its output written in its turn, before the group passes the panic on. A program that ends with an uncaught panic or a deadlock first writes everything still held, innermost groups first, then the message on stderr. Nothing printed is lost.
- `group g interleaved { body }` (with an `until`, `group g interleaved until clock.after(ms) { body }`) turns this off: its tasks print directly, as the body does, so their output interleaves in the order it happens. Use it for tasks that run until stopped or log as they go (a server's connections, watchers), where waiting for earlier tasks would hold their output back for as long as those run. The `http` module's servers use it.
- Held output is limited to 4 MiB for the whole program. A print that would go past it makes its group give up order: what the group holds is written at once, in start order, and its tasks print directly from then on, as if it were `interleaved`. Reading `Stdin` does the same for every group holding the reading task's output, so a prompt shows before the program waits for the answer.
- In every case each `print` and `write` reaches stdout whole, never mixed with another task's. Stderr, where panics and `error:` go, and where `root.stderr` writes, is never held: a line written there comes out at once, after whatever stdout output has been written out so far.

### Channels

```
let c: Chan[Int] = channel(8)        // holds up to 8 values; channel(0) holds none
let total = group g {
    g.go(|| {                         // returns (): adds no item
        for i in [1, 2, 3] { c.send(i) }
        c.close()
    })
    g.go(|| {
        let mut sum = 0
        let mut more = true
        while more {
            match c.recv() {
                Some(v) => { sum = sum + v },
                None => { more = false },
            }
        }
        sum
    })
}                                    // [6]
```

- `channel(n)` creates a `Chan[T]` holding up to `n` values; `T` comes from the annotation or from use. A negative capacity panics.
- `channel(0)` is unbuffered: `send` waits until a receiver takes the value, so sender and receiver meet. In a `select`, an unbuffered send arm is ready only while a receiver is waiting, and a receive arm only while a sender is waiting (or the channel is closed).
- `c.send(v)` waits while the channel is full; sending on a closed channel panics, and so does a send that is waiting when the channel is closed.
- `c.recv()` waits while the channel is empty and returns `Some(v)`; once the channel is closed and drained it returns `None`.
- `c.close()` closes it; closing twice panics.
- A channel is shared, not copied: tasks that capture the same channel talk through it.

### select

`select` waits on several channel operations and runs the arm of the one that happens:

```
while nums_open || words_open {
    select {
        n = nums.recv() if nums_open => match n {
            Some(x) => { total = total + x },
            None => { nums_open = false },      // nums is closed and empty
        },
        w = words.recv() if words_open => match w {
            Some(s) => { letters = letters + s },
            None => { words_open = false },
        },
        results.send(total) => (),
        _ => (),                                 // optional: do not wait
    }
}
```

- An arm is `name = ch.recv()` (the name gets `Option[T]`; `None` means closed and empty), `ch.send(value)`, a timeout `clock.after(ms)`, or `_`. Like `match`, `select` is an expression and every arm has the same type.
- Arm by arm, in the order written, each arm's guard is evaluated first, then its channel and the value it sends (or the clock and the milliseconds); this holds for an arm whose guard is false too. Then the first ready operation in the order written runs, so list the channel you want served first first. With no ready operation, `_` runs if there is one; otherwise `select` waits until one is ready.
- A closed channel is always ready to receive (`None`), so turn its arm off with a guard: `if cond` after the operation skips the arm when `cond` is false. If every arm is off and there is no `_`, `select` panics instead of waiting forever.
- A send arm that is not chosen sends nothing. A send arm on a closed channel panics, as `send` does.
- `clock.after(ms)` is ready once `ms`, an `Int[ms]`, has passed since the `select` started (after its operands were evaluated); zero or less is ready at once. It takes its place in the order like any arm, so a channel arm written before it still wins when both are ready. A `select` may have several timeouts: the earliest is ready first, and of two equal ones the first written wins. A timeout cannot go together with `_`, which never waits (E0003). `clock` must be the `Clock` capability itself; `after` exists only as a `select` arm.

```
let reply = select {
    r = replies.recv() => r ?? "closed",
    clock.after(500ms) => "timed out",
}
```

To wait for something until a deadline across a loop, compute the remaining time each round: `clock.after(deadline - clock.now_ms())`.

### Shared state: Atomic and Shared

```
let hits = atomic(0)                              // an Int tasks share
let seen: Shared[Map[Str, Int]] = shared(map())   // a value tasks share
let _ = group g {
    for page in pages {
        g.go(|| {
            hits.add(1)
            seen.update(|m| {
                let mut m2 = m
                m2[page] = (m.get(page) ?? 0) + 1
                m2
            })
        })
    }
}
// hits.get() is pages.len(), and seen counts every page, whatever the order
```

Besides channels, two built-in types hold state that tasks share and change. Like a channel, each is shared, not copied: tasks that capture the same one see each other's changes, and so does code that passes it on.

- `atomic(n)` makes an `Atomic` holding the `Int` `n`. `a.get()` reads it; `a.set(n)` replaces it; `a.add(n)` adds `n` and returns the **new** value, so `let id = next.add(1)` hands out ids; `a.swap(n)` replaces it and returns the **old** value; `a.compare_and_set(old, new)` replaces it only if it still holds `old`, returning whether it did. Each is one atomic step of the processor, never torn and never lost (`add` wraps on overflow, as `+%` does).
- `shared(v)` makes a `Shared[T]` holding `v`. `s.get()` returns the value as it is now: a snapshot, which later changes do not touch (values are copy-on-write, so this copies nothing). `s.set(v)` replaces it. `s.update(f)` applies `f: fn(T) -> T` to the value and stores the result, which it also returns, as one step: updates from many tasks apply one at a time, each to the result of the one before, so none is lost. `f` gets its own copy of the value, as any function does, so changing a large list or map in it copies it first; for heavy contention on large values, split the state into several `Shared`s or count with an `Atomic`.
- If `f` panics, or its task is cancelled while it runs, the value stays as it was and the panic or the cancellation goes on.
- **`f` must not wait.** It runs holding the value's lock, so it may only compute: no channel operation, `select`, `group`, `clock.sleep`, socket, stdin, program, blocking C call (section 9), and no use of a `Shared` (that one would wait for itself, another could wait for a task that waits for this one). When `f` is a closure literal the compiler checks what is written in it (E0312); what happens in functions it calls is checked as it runs: a wait there panics with `update must not wait` (at the `update`), before it could deadlock. Natively a task waiting for the lock spins briefly and then parks, so it never holds up a worker thread; since the holder never waits, the lock is always about to be let go, and a task waiting for it does not stop for a cancellation until it has it.
- The rules of channels: a function that takes an `Atomic` or a `Shared` (even in a list or an option) is not pure (section 9); a value holding one cannot become `dyn` (E0112), be a map key (E0113), be compared or interpolated (E0201), and cannot be stored in a struct or enum field (E0305), so everything a function can change in place is visible in its parameters and its captures. They print as `<atomic>` and `<shared>`.
- An `Atomic` is a 64-bit atomic and a `Shared` a reference-counted value behind a lock that parks tasks.

### Time

```
clock.sleep(250ms)                    // wait a quarter of a second
```

- `clock.sleep(d)` waits at least `d`, an `Int[ms]`: `clock.sleep(5s)` and `clock.sleep(n.with_unit(ms))` work, `clock.sleep(5000)` is an error (section 4, Units of measure). Other tasks keep running, and natively no thread waits. Time is measured on a monotonic clock, so changing the system time does not shorten or stretch a sleep.
- Waiting needs the `Clock` capability like reading the time does, so a pure function cannot depend on timing. For deterministic tests, ask for `clock: virtual Clock` (section 12): sleeps, `select` timeouts and group deadlines then run on virtual time, which jumps ahead whenever every task is waiting, so timeout logic is tested instantly and gives the same result every run. A fake through an interface (`interface Sleeper { fn sleep(self, ms: Int[ms]) }`) works too; `Clock` satisfies such interfaces (section 4).

### Deadlines and cancellation

```
let pages = group g until clock.after(2s) {
    for u in urls {
        g.go(|| fetch(net, u))
    }
}
// pages: List[Option[Str]], None for each fetch still running at the deadline
```

- `group g until clock.after(ms) { body }` gives the group a deadline `ms` after it starts, an `Int[ms]`. Its value is a `List[Option[T]]`, in start order: `Some(v)` for a task that finished, `None` for a task the deadline cancelled. As in any group, tasks that return `()` are left out of the list.
- At the deadline every task still running is cancelled. Timers ring in the order they are due, also when the program was too busy to notice them in time: a deadline that passed no later than a task's `clock.sleep` or `select` timeout was due stops that task there, even if both were already due when it next got to run, and a sleep due before the deadline returns. A cancelled task stops at its next wait or checkpoint: if it is waiting (on a channel, a `select`, `clock.sleep`, a socket, stdin or a group) it stops at once; otherwise it stops when it next has to wait or reaches a checkpoint. Every loop round (`while`, `for`, and the loops the compiler makes of list pipelines) and every function call is a checkpoint, so a task that only computes, in a loop or by recursion, is stopped too, as is a long sort (`sort`, `sort_by`), which checks as it goes and, stopped, leaves the list as it was. What has no checkpoint cannot be stopped: a C call (section 9) runs until it returns (a task waiting for a `blocking` one stops waiting, and the call ends in the background), as does any other single built-in operation. A task that finishes without reaching a wait or a checkpoint after the deadline keeps its result. A task started after the deadline never runs, and `ms <= 0` cancels every task before it starts.
- A cancelled task unwinds as a panic does: everything it owns is freed and sockets it holds are closed. A group the task is running cancels its own tasks too and waits for them. `catch` inside the task does not stop a cancellation, and a cancellation is not a panic: the group passes nothing on for it. A panic in another task of the group is still passed on once every task has stopped.
- The `defer`s a cancellation runs on the way out are not stopped at checkpoints: their loops and calls run to the end. They still stop at a wait, as the cancelled task would (so a deferred body cannot hang on a channel or a socket once its task is cancelled).
- A checkpoint is not an effect: a pure function stays pure (section 9), and its calls are reused and kept as before (section 14). It costs one load of a shared flag and a branch while nothing is being cancelled; a callback from C (section 9) has none, since nothing unwinds through C's frames: it stops at the first checkpoint after the foreign call returns.
- The deadline stops the body too, the same way: if the body is waiting (on a channel, a `select`, `clock.sleep`, a socket or an inner group) it stops there, and otherwise at its next wait or checkpoint; its `defer`s run, groups it opened are cancelled and waited for, and the tasks it did not get to start are not in the list. The group then waits for its tasks and returns as usual, so the code after it runs normally. Only the group's own deadline is caught there: when the task running the body is cancelled, or an outer group's deadline passes, the body stops and the cancellation goes on outwards. A panic in the body is passed on as before.

### Stopping when told to

```
fn main(root: Root) {
    let stop = root.signals.stop_requested()
    let _ = group g until stop.recv() {
        for q in queues() {
            g.go(|| work(q))
        }
    }
    // told to stop, and every worker has stopped
    flush(root.stdout)
}
```

- `group g until ch.recv() { body }` runs the group until the channel `ch`, a `Chan` of anything, closes or gives a value. Then it does what a deadline does: the tasks still running and the body are cancelled as above, and the group's value is a `List[Option[T]]`, with `None` for each task it cancelled. A value it receives is dropped. When `ch` is closed or has a value already, no task of the group runs, as with `ms <= 0`.
- The group waits on `ch` as a task in `recv` does: each value goes to one receiver, in the order they started to wait, and closing `ch` reaches all of them, so one `close` stops every group and task waiting on it. A group that ends first stops waiting and takes nothing.
- For a deadline and a channel both, put one group in another: `group a until stop.recv() { let r = group b until clock.after(ms) { ... } ... }`.
- `root.signals.stop_requested()` returns a `Chan[()]` that closes when the program is first told to stop, by SIGTERM (`kill`, a service manager, Docker, Kubernetes) or SIGINT (Ctrl-C). It is the same channel every time, and since it closes rather than giving a value, every task sees it, however many and whenever they look: `stop.recv()` in a `select` arm, or `group ... until stop.recv()`. Waiting on it is never a deadlock.
- Only asking changes what a signal does. A program that never calls `stop_requested()` is ended by the signal at once, as before (or, as process 1 of a container, not at all: there the system ignores a signal nothing handles, and the container is killed later). So is one that asked and kept no copy of the channel, or that closed the channel itself, since nothing in it could hear.
- Stopping is the program's to do: `main` returns when it is ready, its `defer`s run, and the exit status is what `main` gives (0, or 1 for an `Err`). A second SIGTERM or SIGINT ends the program at once, with no `defer` and no more output, and the status a shell shows for that signal, 143 or 130: so a second Ctrl-C always works. This holds for process 1 of a container too.
- A signal the program was started ignoring stays ignored (`nohup`, a shell script's background job). Other signals are not touched unless asked for with `on`: SIGQUIT and the rest do what the system does by default.
- `root.signals.on(name)` returns a `Chan[()]` that gets a `()` each time the signal `name` comes: `"SIGHUP"` (by custom, read the configuration again), `"SIGUSR1"` or `"SIGUSR2"`; any other name panics (SIGTERM and SIGINT come through `stop_requested`). Each call makes a channel of its own with room for one value, so every task that asked hears each signal; a signal that comes while the value before is still unread is heard once, as the system counts a pending signal once. The channel never closes, and waiting on it is never a deadlock. Asking installs the handler for good: from then on the signal no longer ends the program (SIGHUP's default), and a signal the program was started ignoring stays ignored, as above.

```
let reload = root.signals.on("SIGHUP")
let stop = root.signals.stop_requested()
let mut going = true
while going {
    select {
        reload.recv() => cfg.set(read_config(fs)),
        stop.recv() => { going = false },
    }
}
```
- Kubernetes sends SIGTERM and stops sending the pod new connections at the same time, so some still arrive just after; a `preStop` hook that sleeps a few seconds covers them. It kills what is left 30 seconds after the signal (`terminationGracePeriodSeconds`), `docker stop` after 10.

### Sockets

```
fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on("127.0.0.1:9000")?     // --grant listen=127.0.0.1:9000
    let served = group g {
        let mut i = 0
        while i < 100 {
            match l.accept() {
                Ok(c) => g.go(|| echo(c)),
                Err(e) => root.stdout.print("{e}"),
            }
            i = i + 1
        }
    }
    Ok(())
}
```

- `Listen.on("host:port")` binds; port `0` picks a free port, which `Listener.port()` reports.
- `Listener.accept()` waits for a connection. `Net.connect("host:port")` opens one. When the program or the system has no file descriptor left for a new connection, `accept` waits until one is free, and the connection waits in the system's queue: a server with more clients than it may have open is slow for the last ones, and does not stop.
- An address is `name:port`, `ipv4:port` or `[ipv6]:port`, and grants are written the same way (`--grant net=[::1]`). A grant or an `only` entry may also leave an IPv6 host out of brackets when it gives a port, since the port is what follows the last `:`: `::1:443` is the same entry as `[::1]:443`, so a grant written from variables, `net=$(HOST):$(PORT)`, works for an IPv6 host too. Without a port, write the brackets: `::1` alone reads as host `:`, port 1. A port in a grant or an `only` entry is a decimal number from 0 to 65535, digits alone. A `net` or `listen` grant with anything else after its last `:` (`-1`, `0x1bb`, `1_000`, ` 443`, `+443`, nothing) is refused before the program runs, by `limen` and by a built program alike (`limen: net grant `host:-1`: a port is a decimal number from 0 to 65535`, exit status 2), and in `limen.toml` with E0321; an `only` entry like it grants nothing. The one exception is an IPv6 address's last group written in hex with a letter in it, `fd00::abcd`, which is a host with no port. Listening on `[::]` accepts IPv6 and IPv4. `connect` tries every address a name resolves to, IPv6 and IPv4, in the order the system's resolver gives, until one connects; the error is the last one's. Natively a name lookup runs on a thread of its own, so a cancelled task stops waiting for it.
- `Conn.read()` waits for data and returns what arrived; `""` means the peer closed. `Conn.write(s)` sends all of `s`. Both return `Result`.
- `close()` on a `Listener` or `Conn` makes any task waiting on it get `Err(Failed("... is closed"))`.
- A wait on a connection has no deadline of its own: `time.within(clock, 5s, || ...)` or a group's deadline gives it one. A peer that goes away without closing it (its machine lost, the network cut) is noticed all the same, though not at once: both ends of a TCP connection send keep-alive probes once it has been idle for 15 s, and nine unanswered, about two and a half minutes, make a waiting `read` an `Err(Closed("Connection timed out"))`. A connection with something sent and not acknowledged fails when the system gives up on sending it again, after some 15 minutes on Linux.
- One task at a time reads a connection or accepts on a listener, and one writes a connection. A `read` or `accept` that has to wait while another task is already waiting for the same thing, or a `write` that starts while another task's write on that connection is still going, returns `Err(Failed("another task is already reading this connection"))` (or `accepting on this listener`, `writing this connection`) instead of mixing their data; a read or accept that can go on at once is not refused, and a refused write sends nothing. Both backends behave alike.
- The host of a `net` grant, or of an `only` entry, may stand for many. `*` is every host, and `*.svc` every name that ends in `.svc`, with one or more labels in front: `db.svc` and `db.shop.svc`, not `svc`, nor `db.svc.cluster.local`. Each takes a port as a host does: `net=*.svc:15999`, `net=*:443`. A `listen` grant takes `*` (`listen=*:8080` is that port on any address) but not the end of a name. `net.only("*.svc:15999")` narrows `net=*.svc`, `net=*:15999` or `net=*` to that; under `net=*.svc:15999`, `only` grants nothing for `*:15999` or `*.svc`, which are wider. No IP address matches the end of a name: the end is made of letters, digits, `-` and `.`, and its last label starts with a letter. A `*` anywhere else (`a.*.svc`, `*svc`, `*.`) is refused as a bad port is (`limen: net grant `*svc`: `*` stands alone, or for the start of a name, as in *.example.com`). As with a grant of one host, it is the name that is checked, not the address it resolves to: whoever answers for the names under `.svc` decides where they lead.
- The host may also be a range of addresses: `net=10.42.0.0/16` is every address that starts with those 16 bits, `net=10.42.0.0/16:15001` one port of each, and `net=[fd00::/48]:443` the same for IPv6 (`fd00::/48` without a port needs no brackets). It covers what the program names by address, as pods are, and no name, even one that resolves to an address in the range. The address is written in full: `10.42.7` and `010.42.0.7` are names to a range, and `[::ffff:10.42.0.7]`, an IPv4 address inside an IPv6 one, is in none. `listen` takes a range too. `only` narrows a range to a smaller one inside it or to an address, and `*` to a range. A range starts at its first address, so `net=10.42.3.1/16` is refused, as is a length above 32, or 128 for IPv6.

### UDP

```
// --grant net=1.1.1.1:53/udp
let dns = root.net.udp("1.1.1.1:53")?                // a UdpConn
dns.send(query)?
let answer = dns.recv_within(root.clock, 2000)?      // Bytes

// --grant listen=0.0.0.0:514/udp
let l = root.listen.udp("0.0.0.0:514")?              // a UdpListener
let (data, peer) = l.recv()?                         // (Bytes, UdpPeer)
peer.send("got {data.len()} bytes".to_bytes())?
```

- A grant is for UDP when it ends in `/udp`, and for TCP when it does not, `*` included: `net=HOST:PORT/udp`, `net=HOST/udp`, `net=*/udp`, and the same for `listen` and in `[grants]`. A program that needs both protocols has two entries. `net.only("1.1.1.1:53/udp")` narrows to UDP, and `net.only("1.1.1.1:53")` to TCP. Anything else after a `/` is refused before the program runs, as a bad port is; an `only` entry like it grants nothing.
- `Net.udp("host:port")` gives a `UdpConn`, which speaks to one peer: the kernel drops what anyone else sends it. Connecting sends nothing, so it succeeds whether or not anybody listens there. A name is looked up as for `connect`, and the first address there is a route to is used.
- `Listen.udp("host:port")` binds; port `0` picks a free port, which `port()` reports, and `[::]` hears IPv6 and IPv4. Each datagram comes with a `UdpPeer`, the capability to answer its sender. Nothing else makes one, so a program with only `Listen` can answer but not call. It can be kept and used from another task, and works until its listener is closed. A sender's address can be forged: before sending a peer much more than it sent, make it prove that it receives.
- One `send` is one datagram, and one `recv` gives one, whole. An empty datagram is a datagram, not the end of anything. One too large to send (more than 65,507 bytes over IPv4) is an `Err`, and nothing is sent. Datagrams can be lost, doubled or reordered, so a program that needs an answer uses `recv_within` and asks again.
- When nobody listens at a `UdpConn`'s port, the next `send` or `recv` may give `Err(Refused("Connection refused"))`. The socket stays usable after that, as it does after a deadline.
- One task at a time waits to receive from a socket; a second one gets `Err(Failed("another task is already receiving on this socket"))`. Any number may send at once. `close()` makes a waiting task, and every later use, get `Err(Failed("socket is closed"))`.

### TLS

```
// client: --grant net=api.example.com
let c = root.net.connect_tls("api.example.com:443")?
c.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nConnection: close\r\n\r\n")?

// server: --grant listen=0.0.0.0:8443 --grant fs=/etc/myapp:ro
let cert = root.fs.read("cert.pem")?
let key = root.fs.read("key.pem")?
let l = root.listen.on_tls("0.0.0.0:8443", cert, key)?
```

- `Net.connect_tls("host:port")` connects like `connect`, then does the TLS handshake and returns a `Conn`. Everything that works on a `Conn` works on it unchanged: `read`, `write`, `close`, the one-reader-one-writer rule, and the `http` module.
- The server's certificate is always verified: its chain against the trusted certificates, and its name (or IP address, when `host` is one) against `host`. There is no switch to turn this off. A failure is `Err(Failed("tls: certificate verify failed: ..."))`, for example `self-signed certificate` or `hostname mismatch`.
- The trusted certificates are the system's (see "TLS library" below). Whoever starts the program can replace them with the standard `SSL_CERT_FILE` (a PEM file) or `SSL_CERT_DIR` environment variables, as for curl, Python or Go; this is how tests trust a locally made certificate. The program itself cannot change what the system trust accepts; it can only make a `Net` that trusts certificates it was given, with `trusting`.
- `net.trusting(ca)` returns `Result[Net, IoError]`: a `Net` with the same allowlist whose TLS connections (`connect_tls`, `https` in `get` and the `http` module, `start_tls` on the connections it opens) verify the server against the certificates in `ca` only, in place of the system's store; `SSL_CERT_FILE` and the like do not change it. `ca` is PEM text with one or more `CERTIFICATE` blocks (other blocks are passed over, and `\r\n` line ends are fine). Text with no certificate is `Err(Failed("tls: no PEM certificate in the CA text"))` and a certificate block that is cut short or does not decode is `Err(Failed("tls: a PEM certificate in the CA text does not parse"))`, at the call, never at the first connection. Name checking is unchanged. Calling `trusting` on a trusting `Net` replaces the trust; it does not add to it, and it keeps the certificate the `Net` presents, if any (`presenting`). It changes no other `Net`: the one it was called on keeps its trust. `only` on a trusting `Net` keeps the trust, and the new `Net` keeps the one it came from's revocation, as `only` does (revoking that one withdraws it; `trusting` on a revoked `Net` is `Err(Denied("net: revoked"))`). It parses text and does no I/O, so it is not an effect, and a function that calls it on a `Net` it was given needs `Net`, as for `only`. The certificates are plain text, read with whatever capability holds them (in a Kubernetes pod, the service account's `ca.crt` through `Fs`).
- `net.presenting(cert, key)` returns `Result[Net, IoError]`: a `Net` like the one it was called on (its allowlist, its trust, its revocation) whose TLS connections present a client certificate when the server asks for one, as Kubernetes API servers do for a kubeconfig's user. `cert` is the PEM text of the certificate, optionally followed by the intermediate certificates of its chain, and `key` the PEM text of its unencrypted private key, as for `on_tls`. Text with no certificate is `Err(Failed("tls: no PEM certificate in the certificate text"))`, a certificate block that is cut short or does not decode `Err(Failed("tls: a PEM certificate in the certificate text does not parse"))`, a key that is missing, cut short or encrypted `Err(Failed("tls: no unencrypted PEM private key in the key text"))`, and a key that is not the certificate's `Err(Failed("tls: the private key does not match the certificate"))`, all at the call. Calling it again replaces the certificate. `trusting` and `presenting` each keep what the other set, in either order; `only` and `revocable` keep both. On a revoked `Net` it is `Err(Denied("net: revoked"))`. Like `trusting`, it parses text and does no I/O, and a function that calls it on a `Net` it was given needs `Net`.
- `Listen.on_tls("host:port", cert, key)` binds like `on`; `accept()` then returns TLS connections. `cert` is the PEM text of the certificate, optionally followed by the intermediate certificates of its chain, and `key` the PEM text of its unencrypted private key. A certificate that cannot be parsed or a key that does not match it is `Err(Failed("tls: ..."))`, and nothing stays bound. `l.replace_certificate(cert, key) -> Result[(), IoError]` gives the listener another one while it listens, on every socket it has: connections that are open keep theirs, those accepted from then on get the new one. What cannot be used is an `Err` and changes nothing, and so is a listener that does not speak TLS.
- `l.replace_certificates(list) -> Result[(), IoError]` gives a listener several certificates at once, for a server of several names. Each item is the PEM text of a certificate, its chain and its key, one after another. A client that names the host it wants (SNI) gets the first certificate whose names cover it, `*.` in them standing for one label; any other client gets the first of the list. It replaces what was there, whichever of the two functions set it.
- How this fits the capabilities: the certificate and key are plain text, so the program reads them with whatever capability holds them (usually `Fs`, or `Env` for secrets passed in the environment) and passes the text on. Serving TLS needs only the `Listen` grant for the address; there is no separate grant and no path the runtime opens behind the program's back.
- ALPN (RFC 7301), which lets the two ends agree on the protocol the connection speaks, such as `h2` for HTTP/2: `net.offering(protocols)` returns `Result[Net, IoError]`, a `Net` like the one it was called on (its allowlist, trust, presented certificate and revocation, all kept in either order with `trusting`, `presenting` and `only`) whose `connect_tls` connections offer `protocols`, a `List[Str]`, in order of preference. On the server side, `listen.offering(protocols)` returns a `Listen` whose `on_tls` listeners pick the first of `protocols`, in their order, that the client offered, and pick none when the client offers none of them (the connection goes on without a protocol rather than failing). `conn.protocol()` is the protocol agreed on, `""` when none was (no offer, a server without ALPN, or a plain TCP connection). Each name must be 1 to 255 bytes, `Err(Failed("tls: a protocol name must be 1 to 255 bytes"))`, and all of them 65535 bytes at most; an empty list offers nothing. Like `trusting`, it does no I/O. On a revoked `Net` or `Listen` it is `Err(Denied("net: revoked"))` or `Err(Denied("listen: revoked"))`. `Net.get` and the `http` module (section 19) offer nothing whatever their `Net` offers, since they speak HTTP/1.1; `start_tls` offers what its connection's `Net` offers. The `http2` module (section 19) offers `h2`.
- `conn.start_tls(host)` starts TLS on a connection that is already open, for protocols that ask for it inside plain TCP (Postgres's SSLRequest, SMTP's STARTTLS): the client handshake runs on the same socket, and the server's certificate is checked against `host` as in `connect_tls`. It returns `Result[(), IoError]`; afterwards `read` and `write` go through TLS. It holds both the reading and the writing side while it runs (another task using the connection meanwhile is an error), a connection already speaking TLS is an error, and a failed handshake closes the connection.
- A server connection does its handshake during its first `read` or `write`, so `accept()` never waits for a slow client, and a failed handshake is that `read`'s error. A client connection has done its handshake when `connect_tls` returns.
- Handshakes, reads and writes park the task like plain socket operations; no worker thread blocks. Cancellation (a group deadline) works the same.
- TLS 1.2 or later. Clients do not send certificates and servers do not ask for them. `close()` sends the TLS close message. A peer that closes without one may have been cut off by someone in between, so that `read` is `Err(Closed("tls: the connection was closed without a TLS close message, so the data may be cut short"))` rather than `""`. `Net.get` and the `http` client still accept such a response when its `Content-Length` or chunked body shows it is complete, and refuse one whose body runs until the close.
- Errors from TLS start with `tls: `. Both backends use the same TLS code, so they verify and fail alike.

#### TLS library

TLS is OpenSSL (1.1.1 or later): programs that use `Net.get`, `connect_tls`, `trusting`, `presenting`, `offering` or `on_tls` are linked with it. It is found when limen is built: `$LIMEN_OPENSSL` (an install prefix) if set, else `pkg-config openssl` (looking in Homebrew's `openssl@3` first), else the system headers. On macOS that is Homebrew's `openssl@3` (`brew install openssl@3`), whose trusted certificates are Homebrew's `cert.pem` bundle; on Linux it is the distribution's libssl (`libssl-dev` or `openssl-devel` to build), trusting the distribution's certificate store. Native programs link OpenSSL's shared libraries, so a binary from `limen build` that uses TLS needs them where it runs. Once OpenSSL has done a server's TLS 1.3 handshake, the runtime reads and writes the connection's records itself, with OpenSSL's ciphers. If OpenSSL is not found, limen still builds and runs everything else, and every TLS operation fails with `Failed("tls: ... built without TLS ...")`. The macOS release binary has OpenSSL linked in (`LIMEN_OPENSSL_STATIC=1` with `LIMEN_OPENSSL`); when the trust store OpenSSL was built with isn't on the machine and neither `SSL_CERT_FILE` nor `SSL_CERT_DIR` is set, clients trust the system's bundle (`/etc/ssl/cert.pem` on macOS). A native program that uses TLS still needs OpenSSL's headers and libraries where it is built, and the build says so when they're missing.

### Running programs

```
fn main(root: Root) -> Result[Int, IoError] {
    let r = root.exec.run("git", ["status", "--short"])?    // --grant exec=git
    root.stdout.write(r.stdout)
    Ok(r.code)
}
```

- `Exec.run(program, args)` runs `program` with the list `args`, waits for it to finish, and returns `Ok(ProcessOutput { code, stdout, stderr })` with its exit status and everything it wrote. A child killed by signal N has code 128 + N.
- It is `Err(Denied(...))` if the program is not granted, or not with these arguments (argument prefixes, section 9), `Err(NotFound(...))` if there is no such program, and `Err(Failed(...))` if it cannot be started for another reason. A non-zero exit status is not an error; check `code`.
- Waiting for the child parks only the calling task, so a group can run several programs at once.
- A task cancelled while its program runs (a group's deadline, section 10) stops the program: it gets SIGTERM, and SIGKILL if it is still running 5 seconds later. The task does not wait for that; it unwinds at once. Only the program itself is told, not the programs it started: a shell script that should pass it on runs its last command with `exec`, or sets a `trap`. A run in a `defer` of a cancelled task goes on to its end.
- `Exec.start(program, args)` starts `program` and returns `Ok(Process)` while it runs, to pass data through it a piece at a time. The grants, the environment and the errors are `run`'s. Its stdin and stdout are pipes that the `Process` holds the other ends of:

  ```
  let p = root.exec.start("gzip", ["-c"])?    // --grant exec=gzip
  p.write("hello")?
  let r = p.wait()?                           // r.stdout is the compressed text
  ```

  - `p.read()` waits until the program has written something and gives what is there, `""` once its output has ended. `p.read_full(n)` waits for `n` bytes, at most 64 MB, and gives fewer only at the end. `p.write(s)` returns once the pipe has taken all of `s`, and fails with `Closed("exec: the program reads no more of its input")` when nobody reads it any more. `p.close_input()` ends the program's input, and doing it twice does nothing.
  - A pipe holds only so much, so a program that answers while it is still being written to needs two tasks, one that writes and one that reads; a single task that writes everything first can wait for ever. One task may read and one may write at a time: a second one gets `Err(Failed(...))`.
  - `p.wait()` closes the input, reads what is left of the output, waits for the program to end and gives a `ProcessOutput`: its `code` as `run` gives it, in `stdout` the output no `read` has taken, and in `stderr` the last 1 MB the program wrote there. So `start` and then `wait` is `run`. Call it once the writing is done; a task that still writes gets an error. Waiting again gives the same `code` and an empty `stdout`.
  - `p.stop()` closes both pipes and sends SIGTERM, and SIGKILL if the program is still running 5 seconds later. It does not wait. `p.wait()` after it gives the code, 143 for a program that SIGTERM ended.
  - A `Process` nobody holds any more stops its program in the same way, so a program never outlives the function that started it and gave its `Process` to nobody, whether that returned, panicked or was cancelled. Only the program itself is told, as with `run`.
  - What the program writes to stderr is kept in a file without a name in the temporary directory until the `Process` is gone, all of it: one that runs for long should be told to write little there.
- `Exec.replace(program, args)` makes this process `program`, as `execve` does: it gets the terminal, stdin, the exit status and the signals, and nothing of the Limen program runs again, in any task. What stdout has buffered is written first. The grants, the environment the program gets (PATH and the variables the `Env` grant names) and the search through PATH are `run`'s. It returns only when the program cannot be started: `Err(Denied(...))` or `Err(Failed(...))` as `run` gives them, never `Ok`. A native program's exit-time reports (`LIMEN_LEAKCHECK`, coverage) do not happen once it has replaced itself.

### HTTP

```
let resp = net.get("http://127.0.0.1:8080/status")?
if resp.status == 200 {
    out.print(resp.headers.get("content-type") ?? "no type")
    out.print(resp.body)
}
```

- `Net.get(url)` sends one HTTP/1.1 `GET` (with `Host`, `User-Agent: limen`, `Accept: */*` and `Connection: close`), reads until the server closes, and returns `HttpResponse { status, headers, body }`.
- Every status is `Ok`, including 404 and 500; redirects are returned, not followed. An `Err` means the server could not be reached (`Refused` when nobody listens there), closed the connection before the response was complete (`Closed`), or answered with something that is not valid HTTP (`Failed`); responses over 64 MiB, with more than 64 KiB of headers or with more than 1000 header lines are refused.
- `headers` is a `Map[Str, Str]` with lowercased names, in the order they arrived; a repeated header's values are joined with `", "`. The body is decoded from chunked transfer encoding or cut to `Content-Length`.
- `https://` URLs go over `Net.connect_tls` (port 443 unless given), with the certificate checks described under TLS. URLs may name an IPv6 address: `http://[::1]:8080/`. A server that never answers keeps `get` waiting; give it a deadline with `time.within(clock, ms, || net.get(url))`. For other methods, request headers or bodies, use `http.request` from the `http` module, which works over `Net.connect` and `Net.connect_tls`.

## 11. Built-in methods

Methods take the receiver by value and never modify it, except `push`, `truncate`, `pop` and `remove`, which need a `mut` place. Those satisfy no interface method, even one declared `mut self` (section 4); a built-in type satisfies interfaces through its other methods.

### Str

| Method | Result |
| --- | --- |
| `len()` | `Int`, bytes |
| `is_empty()` | `Bool` |
| `lines()` | `List[Str]`, split on `\n`, stripping a trailing `\r` and dropping one final empty line |
| `split(sep)` | `List[Str]`, keeping empty pieces (`"a,,b".split(",")` is `["a", "", "b"]`); `split("")` splits into single bytes |
| `chars()` | `List[Str]`, one string per UTF-8 code point; a byte that does not start a well-formed one is a piece of its own, so `s.chars().join("") == s` always |
| `trim()` | `Str` without leading and trailing spaces, tabs, newlines, `\r` and form feeds |
| `contains(s)`, `starts_with(s)`, `ends_with(s)` | `Bool` |
| `to_upper()`, `to_lower()` | `Str`, ASCII only |
| `replace(a, b)` | `Str`, every occurrence |
| `parse_int()` | `Option[Int]`, decimal with an optional sign, surrounding whitespace allowed |
| `parse_float()` | `Option[Float]`, decimal with optional sign, point and exponent (`"2.5e3"`); no hex, `nan` or `inf` |
| `slice(lo, hi)` | `Str`, bytes `lo` up to `hi`; out-of-range bounds are clamped, so it never panics |
| `index_of(s)` | `Option[Int]`, byte offset of the first occurrence |
| `last_index_of(s)` | `Option[Int]`, byte offset of the last occurrence (`"a/b/c".last_index_of("/")` is `Some(3)`); an empty `s` is found at the end, `Some(len())` |
| `bytes()` | `List[Int]`, each byte as 0-255; index it to scan a string fast |

A text can be built piece by piece: `s = s + x` and `s = "{s}{x}"` add to the end of `s` in place while nothing else holds it, so building `n` bytes costs `O(n)`, as with `Bytes`. The same goes for a struct field (`p.title = p.title + x`), a list or map entry (`m[k] = m[k] + x`) and a `mut` parameter. A text something else holds is copied first, once.

### Bytes

Binary data, kept apart from text so a byte buffer is never printed or concatenated as a string by mistake. Natively it is stored like a `Str`, so conversions cost one reference.

| Method | Result |
| --- | --- |
| `bytes(list)` (function) | `Bytes` from a `List[Int]`; an item outside 0 to 255 panics |
| `bytes_of(x, n)` (function) | `n` bytes, each `x`; a byte outside 0 to 255 or a negative `n` panics |
| `s.to_bytes()` (on `Str`) | the string's bytes |
| `len()`, `is_empty()` | `Int`, `Bool` |
| `b[i]`, `get(i)` | `Int` (0 to 255; panics out of range), `Option[Int]` |
| `slice(lo, hi)` | `Bytes`, clamped like `Str.slice` |
| `to_list()` | `List[Int]` |
| `to_str()` | `Str` with the same bytes (no check: a `Str` may hold any bytes) |
| `u8(at)`, `i8(at)` | the byte at `at` as `UInt8`, `Int8` |
| `u16_be(at)`, `u16_le(at)`, `i16_be(at)`, `i16_le(at)` | the 2 bytes from `at`, big- or little-endian, as `UInt16`, `Int16` |
| `u32_be(at)`, `u32_le(at)`, `i32_be(at)`, `i32_le(at)` | 4 bytes, as `UInt32`, `Int32` |
| `u64_be(at)`, `u64_le(at)`, `i64_be(at)`, `i64_le(at)` | 8 bytes, as `UInt64`, `Int` |

These change the bytes in place, so the receiver must be a `mut` place (E0205), as for `List.push`, and they cannot be used as values (E0103):

| Method | Effect |
| --- | --- |
| `b[i] = x` | sets byte `i`; `i` out of range, or `x` outside 0 to 255, panics |
| `push(x)` | appends the byte `x`; outside 0 to 255 panics |
| `push_all(other)` | appends the bytes of `other` (`b.push_all(b)` doubles `b`) |
| `truncate(n)` | keeps the first `n` bytes; `n` below 0 or above `len()` panics |
| `clear()` | empties it, keeping its room |
| `reserve(n)` | makes room for `n` more bytes without growing again; negative `n` panics |
| `put_u8(at, x)`, `put_i8(at, x)` | writes a `UInt8`, `Int8` at `at` |
| `put_u16_be(at, x)` ... `put_i64_le(at, x)` | writes the value of each read above, same names with `put_`, same types (`put_i64_be` takes an `Int`) |
| `put_simd(at, v)` | writes the lanes of the `Simd` `v` at `at`, little-endian, as memory holds them (a `Bool` lane as 0 or 1); `simd(b, at)` reads them back (section 11) |

Byte patterns (section 7) take a `Bytes` apart with its lengths checked: `bytes[kind, len: u16_be, body: bytes(len)]`.

A read or a `put_` that does not fit inside the bytes panics with `4 bytes at offset 6 are out of range for bytes of length 8`: `put_` overwrites, it never grows the bytes, so append first (`b.push_all(bytes_of(0, 4))`) and write after.

`+` concatenates, `==` and `<` compare byte by byte, and `Bytes` can be a map key. Building with `push` and `push_all` costs as much as the bytes built, and so does `b = b + x` in a loop (as with `Str`, below) while nothing else holds `b`. Capabilities still read and write `Str`; convert with `to_bytes()` and `to_str()`, which cost nothing when the bytes are held once.

### Int, Float, Float32, Bool

| Type | Methods |
| --- | --- |
| `Int` | `to_int8()`, `to_int16()`, `to_int32()`, `to_uint8()`, `to_uint16()`, `to_uint32()`, `to_uint64()` (wrapping: `(-1).to_uint8()` is `255`, `200.to_int8()` is `-56`), `to_str()`, `to_float()`, `to_float32()`, `abs()`, `min(n)`, `max(n)`, `to_char()` (the UTF-8 text of a code point, `65.to_char()` is `"A"`; invalid code points give U+FFFD), `shift_right_unsigned(n)` (`>>` shifting in zeros instead of the sign: `(-1).shift_right_unsigned(60)` is `15`; a count of 64 or more gives `0`, a negative one panics) |
| `Int8` to `Int32`, `UInt8` to `UInt64` | `to_int()` (a `UInt64` past the largest `Int` wraps to a negative one; a signed value keeps its sign), `to_float()` (the nearest `Float`, ties to even, as IEEE 754 rounds: `(2^63 + 1025).to_float()` is `9223372036854777856.0`), `to_float32()` (the nearest `Float32`, the same way), `to_str()`, `to_int8()` to `to_int32()` and `to_uint8()` to `to_uint64()` (wrapping: `(-1).to_int8().to_uint16()` is `65535`), `min(n)`, `max(n)`, `rotate_left(n)`, `rotate_right(n)` (the bits, by `n` modulo the width); and on `Int8` to `Int32`, `abs()` (the smallest value has none, and panics) |
| `Float` | `to_str()`, `to_int()` (truncates; NaN gives 0), `abs()`, `sqrt()`, `to_fixed(d)` (exactly `d` decimals, 0 to 30, rounded as C's printf rounds: `3.14159.to_fixed(2)` is `"3.14"`; NaN and infinities give `nan`, `inf`, `-inf`), `to_float32()` (the nearest `Float32`) |
| `Float32` | `to_str()`, `to_float()` (exact), `to_int()` (truncates; NaN gives 0, out of range saturates), `abs()`, `sqrt()` (correctly rounded, as IEEE 754 has it) |
| `Bool` | `to_str()` |

### List[T]

| Method | Result |
| --- | --- |
| `len()`, `is_empty()` | `Int`, `Bool` |
| `get(i)`, `first()`, `last()` | `Option[T]` |
| `push(x)` | `()`, appends in place: a built-in `mut self` method, so the list must be a `mut` place (section 4) |
| `pop()` | `Option[T]`, takes the last item off in place, `None` when empty; O(1), and a `mut` place as for `push` |
| `truncate(n)` | `()`, keeps the first `n` items in place, a `mut` place as for `push`; panics when `n` is negative or above the length ("cannot truncate a list of length 3 to 5"). The list keeps its room, so pushing after it does not allocate |
| `put_simd(at, v)` | `()`, writes the `N` lanes of the `Simd[T, N]` `v` over the items `at` to `at + N - 1` in place, a `mut` place as for `push`; `simd(xs, at)` reads them back (section 11). It never grows the list, and panics, before writing any, when they do not fit ("2 items at offset 2 are out of range for a list of length 3"). The number of lanes must be known where it is written (E0207: `xs.put_simd(0, splat(1))` alone does not say it) |
| `contains(x)` | `Bool` |
| `reverse()`, `take(n)`, `skip(n)` | `List[T]`; `take` and `skip` clamp out-of-range counts |
| `sort()` | `List[T]`, stable, in the order of `<`; `T` must be ordered (section 5) |
| `map(f)`, `filter(p)` | `List[U]`, `List[T]` |
| `par_map(f)` | `List[U]`, what `map(f)` gives, worked out by tasks on every core (section 10, `par_map`) |
| `fold(init, f)` | `U`, with `f: fn(U, T) -> U` |
| `join(sep)` | `Str`; `List[Str]` only (for other items, `xs.map(\|x\| "{x}").join(sep)`) |
| `sum()` | `Int`; `List[Int]` only |
| `any(p)`, `all(p)` | `Bool`: `p` holds for some item, for every item (`true` on an empty list) |
| `count(p)` | `Int`, the items for which `p` holds |
| `find(p)` | `Option[T]`, the first item for which `p` holds |
| `sum_by(f)` | `Int`, the sum of `f(x)` with `f: fn(T) -> Int` |
| `min()`, `max()` | `Option[T]`, `None` when empty; `T` must be ordered |
| `min_by(key)`, `max_by(key)` | `Option[T]`, the first item with the smallest or largest `key(x)`; the key must be ordered |
| `flat_map(f)` | `List[U]`, the lists `f(x)` joined, with `f: fn(T) -> List[U]` |
| `take_while(p)`, `skip_while(p)` | `List[T]`, the items before the first one for which `p` fails, and the rest |
| `with_index()` | `List[(Int, T)]`, each item with its position: `for p in xs.with_index() { ... p.0 ... p.1 }` |
| `zip(ys)` | `List[(T, U)]`, pairs up to the shorter list's length |
| `distinct()`, `distinct_by(key)` | `List[T]`, the first item of each value (or key), in order; the value or key must be a map key type |
| `sort_by(key)` | `List[T]`, stable, in the order of `key(x)`, which is computed once per item; the key must be ordered |
| `partition(p)` | `(List[T], List[T])`, the items for which `p` holds and the others, each in order |
| `chunks(n)` | `List[List[T]]`, consecutive pieces of `n` items, the last one shorter; `[]` when `n` is below 1 |
| `windows(n)` | `List[List[T]]`, every run of `n` neighbors, in order: `[1, 2, 3].windows(2)` is `[[1, 2], [2, 3]]`; `[]` when `n` is below 1 or above the length |
| `chunk_by(key)` | `List[List[T]]`, runs of neighbors with equal `key(x)`: `[1, 1, 2, 1].chunk_by(\|x\| x)` is `[[1, 1], [2], [1]]` |
| `group_by(key)` | `Map[K, List[T]]`, the items by `key(x)`, keys in order of first appearance; the key must be a map key type |
| `count_by(key)` | `Map[K, Int]`, how many items have each key |
| `tally()` | `Map[T, Int]`, how many times each item occurs: `"hello".chars().tally()` is `{"h": 1, "e": 1, "l": 2, "o": 1}` |
| `binary_search(x)` | `Option[Int]`, the index of the first item equal to `x` in a list sorted by `<`, in O(log n); on a list that is not sorted the answer means nothing |
| `partition_point(p)` | `Int`, the first index at which `p` is false, in O(log n), for a list in which `p` holds up to some point and fails from there on. `xs.partition_point(\|y\| y < x)` is where `x` goes to keep `xs` sorted; with a key, `xs.partition_point(\|t\| t.due < day)` |

`xs + ys` is a new list: the items of `xs`, then those of `ys`. Neither operand changes, as with strings.

None of these panic, except when a function passed to them does. The methods from `any` on take functions and are written in Limen; they work the same as the others (a file cannot define a method with one of their names, E0106), and natively they compile like your own code, so a call through a closure literal costs a function call per item. A pipeline of `map` and `filter` before one of them still runs as one loop.

`xs[i]` panics when `i` is out of range; `xs.get(i)` returns `None` instead. Writes go through index and field paths: `groups[i].words.push(w)` and `items[i].qty = 3` both work on a `mut` list. `sort()` uses the order of `<`, so it sorts tuples by their first item, then the second, and structs by their fields in declaration order; `sort_by(key)` sorts by a key; for another order and for inserting or removing at a position, use the `list` module (`list.sort_by(xs, less)`, `insert_at`, `remove_at`, section 19).

Strings compare byte by byte, so `c >= "a" && c <= "z"` tests a one-byte string, such as a character from `chars()`. `slice`, `index_of` and `bytes()` give positions and byte codes.

### Map[K, V]

| Method | Result |
| --- | --- |
| `len()`, `is_empty()` | `Int`, `Bool` |
| `m[k]` | `V`; panics if `k` is missing |
| `get(k)` | `Option[V]` |
| `contains(k)` | `Bool` |
| `m[k] = v` | inserts or replaces (needs `mut`) |
| `m[k].field = v`, `m[k].push(x)`, ... | changes the entry in place (needs `mut`); panics if `k` is missing |
| `remove(k)` | `()`, removes the entry if present (needs `mut`) |
| `keys()`, `values()` | `List[K]`, `List[V]`, in insertion order |
| `entries()` | `List[(K, V)]`, in insertion order |
| `map_values(f)` | `Map[K, U]`, the same keys with `f(v)`, with `f: fn(V) -> U` |
| `filter(p)` | `Map[K, V]`, the entries for which `p(k, v)` holds, with `p: fn(K, V) -> Bool` |
| `merge(other)` | `Map[K, V]`, this map's entries, then `other`'s: a key in both takes `other`'s value and keeps its place here |

For a missing key with a default, write `m.get(k) ?? default`.

### Iter[T]

What a generator returns (section 6), and `.iter()` of a `List`, `Map` or `Set`. A method that has the name of a `List` method gives what that one gives, without a list of all the values in between.

All of these but `next` are lazy: each returns a new `Iter` and runs nothing until a value is pulled.

| Method | Result |
| --- | --- |
| `next()` | `Option[T]`, the next value, or `None` at the end (needs `mut`) |
| `map(f)` | `Iter[U]`, `f(x)` for each value, with `f: fn(T) -> U` |
| `filter(p)` | `Iter[T]`, the values for which `p(x)` holds |
| `take(n)` | `Iter[T]`, the first `n` values; never pulls the `n + 1`th |
| `skip(n)` | `Iter[T]`, the values after the first `n`, which are read when the first value is pulled |
| `take_while(p)`, `skip_while(p)` | `Iter[T]`, the values before the first one for which `p` fails (that one is read, and nothing after it), and the rest |
| `flat_map(f)` | `Iter[U]`, the values of each `f(x)` one after the other, with `f: fn(T) -> Iter[U]`; for a list, return its `iter()`: `pages.flat_map(\|p\| p.items.iter())`. `f` runs on a value once those of the one before have been read |
| `zip(other)` | `Iter[(T, U)]`, pairs, until either ends |
| `with_index()` | `Iter[(Int, T)]`, each value with its position, from 0 |
| `chunks(n)` | `Iter[List[T]]`, lists of `n` values, the last one shorter, holding one at a time; nothing when `n` is below 1 |
| `windows(n)` | `Iter[List[T]]`, every run of `n` neighbors; nothing when `n` is below 1 or there are fewer values |
| `chunk_by(key)` | `Iter[List[T]]`, runs of neighbors with equal `key(x)`; a run is handed out once the value after it has been read |
| `distinct()`, `distinct_by(key)` | `Iter[T]`, the first value of each (or of each key), which must be a map key type; it keeps the ones it has seen |

These read the values there and then. All but `first`, `find`, `any` and `all`, which stop at the value that decides, read to the end, so on an `Iter` without one they never return: `take` first.

| Method | Result |
| --- | --- |
| `to_list()` | `List[T]`, every value, in order |
| `first()` | `Option[T]` |
| `find(p)` | `Option[T]`, the first value for which `p` holds |
| `any(p)`, `all(p)` | `Bool` |
| `fold(init, f)` | `U`, with `f: fn(U, T) -> U` |
| `count(p)`, `sum_by(f)` | `Int`, with `f: fn(T) -> Int` |
| `sum()` | `Int`; `Iter[Int]` only |
| `min()`, `max()`, `min_by(key)`, `max_by(key)` | `Option[T]`, `None` when there are no values; the value or key must be ordered |
| `group_by(key)`, `count_by(key)`, `tally()` | `Map[K, List[T]]`, `Map[K, Int]`, `Map[T, Int]`; the key must be a map key type |

Like every method but `next`, they take the `Iter` by value: `it.first()` leaves `it` where it was, so calling it again gives the same value, and `it.next()` is what moves on.

`xs.iter()` reads a `List[T]`, `m.iter()` a `Map[K, V]` as `(K, V)` entries in insertion order, and `s.iter()` a `collections.Set[T]` in the order values were first added.

### Array[T, N]

`len()` (always `N`), `get(i)`, `contains(x)`, `to_list()`, indexing with `a[i]`, and `for x in a`.

### Simd[T, N]

| Lanes | Methods |
| --- | --- |
| every lane type | `len()` (always `N`), `to_array()` (an `Array[T, N]`), `eq(w)`, `ne(w)` (a mask: `Simd[Bool, N]`); `shuffle(idx)`, with `idx` an `Array[Int, M]` (lane `i` of the result is lane `idx[i]` of `v`, so it has `M` lanes, which must make a `Simd`), and `shuffle_with(w, idx)` (the same, picking from `v`'s lanes and then `w`'s: `0` to `2N - 1`). An index written as a number out of range is E0201; one that is not panics when it is, `lane 4 is out of range for a Simd of 4 lanes` |
| number lanes | `lt(w)`, `le(w)`, `gt(w)`, `ge(w)` (masks); `min(w)`, `max(w)` (lane by lane: lane `i` is `w[i]` when `w[i] < v[i]`, for `min`, else `v[i]`, so a NaN in `v` stays); `sum()` (the lanes added in order, from lane 0, with the scalar `+`, or `+%` for integers: it wraps as the lane type does, and a `Float32` sum is rounded at each step); `min_lane()`, `max_lane()` (the smallest and largest lane, the first one found from lane 0) |
| number lanes, conversions | `to_int()`, `to_int8()` to `to_int32()`, `to_uint8()` to `to_uint64()`, `to_float()`, `to_float32()`, each but the lane type's own: a `Simd` of `N` lanes of that type, each lane what the scalar conversion gives it (it wraps, and a float lane goes to a fixed-size integer through `to_int()`). The result must fit in 64 bytes: `Simd[Int32, 16]`'s `to_int()` is E0201 |
| `Float`, `Float32` lanes | `sqrt()` |
| `Bool` lanes (masks) | `any()`, `all()`, `count()` (how many are true), `not()` (each lane flipped), `choose(a, b)` (a `Simd` of `N` lanes of any type: lane `i` of `a` where lane `i` of the mask is true, else of `b`) |

A sum or a minimum is in a fixed lane order, so it gives the same result everywhere, the same as `limen eval`, whatever instructions the C compiler picks.

### Option[T] and Result[T, E]

`x ?? default` is the value inside `Some` or `Ok`, or `default` otherwise; `default` is evaluated only when it is needed. `??` binds tighter than arithmetic, so `counts.get(w) ?? 0 + 1` adds 1 to the count. There is no `unwrap_or`; using it is error E0105 with a fix that rewrites it. `and_then` is called `flat_map`, as on lists; `and_then` is E0105 with a fix that renames it.

| Method | Result |
| --- | --- |
| `is_some()`, `is_none()` / `is_ok()`, `is_err()` | `Bool` |
| `map(f)` | `Option[U]` / `Result[U, E]`: the value inside passed through `f`; `None` or an `Err` unchanged |
| `flat_map(f)` | the same, with `f` itself returning `Option[U]` / `Result[U, E]`: `parse(s).flat_map(check)` keeps the first error |
| `map_error(f)` (Result) | `Result[T, F]`: the error passed through `f`, an `Ok` unchanged |
| `ok()`, `err()` (Result) | `Option[T]` / `Option[E]`: the value inside an `Ok` or the error inside an `Err`, `None` otherwise: `json.from_value(v).ok()` |

`map_error` was called `map_err`. The old name still works, with warning W0001 and a fix that renames it; it will be removed.

`Str` and `IoError` also have `message()`, from the `Error` interface (section 4): the string itself, and the text of the `IoError`. `e.prefix(text)` is the `IoError` `e` with `text` before its own text and the same variant: `fs.read(p).map_error(|e| e.prefix("config: "))`.

### Chan[T]

| Method | Result |
| --- | --- |
| `send(v)` | `()` |
| `recv()` | `Option[T]` |
| `close()` | `()` |

### Atomic

| Method | Result |
| --- | --- |
| `get()` | `Int` |
| `set(n)` | `()` |
| `add(n)` | `Int`: the new value |
| `swap(n)` | `Int`: the old value |
| `compare_and_set(old, new)` | `Bool`: whether it held `old` and now holds `new` |

### Shared[T]

| Method | Result |
| --- | --- |
| `get()` | `T`: a snapshot |
| `set(v)` | `()` |
| `update(f)` | `T`: `f: fn(T) -> T` applied under the lock, its result stored and returned; `f` must not wait (section 10) |

### Built-in functions

| Function | Meaning |
| --- | --- |
| `panic(msg)` | stop with a message and source location (section 15) |
| `todo()`, `todo(msg)` | code still to be written: of any type, warning W0008 when checked, a panic when reached (section 5, Calls) |
| `catch(f)` | `Result[T, Str]`: run `f: fn() -> T`; `Err(message)` if it panicked (section 15) |
| `channel(n)` | a new `Chan[T]` with capacity `n` |
| `atomic(n)` | a new `Atomic` holding `n` |
| `shared(v)` | a new `Shared[T]` holding `v` |
| `map()`, `map(pairs)` | a new `Map[K, V]`, empty or from a `List[(K, V)]` |
| `bytes(list)` | a new `Bytes` from a `List[Int]` of values 0 to 255 |
| `bytes_of(x, n)` | a new `Bytes` of `n` bytes, each `x` (0 to 255) |
| `splat(x)` | the `Simd[T, N]` expected where it is written, with `x` in every lane: `let zero: Simd[Float32, 8] = splat(0.0)`, `v + splat(1)`; where no `Simd` is expected, E0207 |
| `simd(a)` | the `Array[T, N]` `a` as a `Simd[T, N]` |
| `simd(src, at)` | the `Simd[T, N]` expected where it is written, read from `src` at `at`: from `Bytes`, its `N` lanes little-endian, as memory holds them (a `Bool` lane is a byte that is not 0); from a `List[T]`, its items `at` to `at + N - 1`. Past the end panics (`16 bytes at offset 0 are out of range for bytes of length 10`, `2 items at offset 8 are out of range for a list of length 9`); where no `Simd` is expected, E0207 |
| `assert(cond)` | panic with `assertion failed` unless `cond` is true |
| `assert_eq(a, b)` | panic with `assertion failed: <a> != <b>` unless `a == b` |
| `keep(x)` | `()`; `x` counts as used, so the work that made it is not optimized away (for benchmarks, section 12) |
| `default()` | the default value of the struct or enum expected where it is written, which has `@derive(default)` (section 4, Derive) |
| `embed("path")` | `Str`: the file's text, read when the program is compiled (below) |
| `embed_bytes("path")` | `Bytes`: the file's contents, read when the program is compiled |
| `embed_dir("path")` | `Map[Str, Bytes]`: every file under a directory, by its path inside it (`"css/site.css"`), read when the program is compiled |

A function or variable of your own with one of these names is the one called in its scope: a function in its file, a variable in its block. Other files, the modules a file uses, the standard library and the built-in methods still call the built-in one.

**Embedding files.** `embed`, `embed_bytes` and `embed_dir` read files at compile time and put its contents into the program as a literal, so a program that serves its own page or assets needs no `Fs`:

```
fn main(root: Root) {
    let page = embed("dist/index.html")
    let logo = embed_bytes("logo.png")
    let assets = embed_dir("public")       // assets["css/site.css"]
    ...
}
```

- The path must be a string literal, relative to the file that names it.
- It must stay inside that file's package: the directory of the program's limen.toml (or of the main file when there is none), or a dependency's own directory. An absolute path, a `..` that leaves the package or a symlink that points outside it is error E0405. Without this rule a dependency could put `../../.ssh/id_rsa` into the binary, a read that no grant allows.
- The program's own limen.toml can name more directories its files may embed from, its **embed roots**: `[embed] roots = ["../assets"]`, relative to limen.toml (section 18). A file of the program's package may then embed a file under one of them, still by a path relative to itself (`embed("../assets/logo.png")`). Dependencies keep the package-only rule: a dependency's limen.toml that declares embed roots is E0321.
- `embed` requires UTF-8 text (E0405 otherwise); `embed_bytes` takes any file. The standard library embeds nothing.
- `embed_dir` takes every file under the directory and its subdirectories, keyed by its path inside it with `/` between parts, in sorted order. Names starting with `.` (`.git`, `.env`, `.DS_Store`) are left out, at any depth. Every file and subdirectory, links included, must stay inside the package, or the embed root holding the directory (E0405), and a directory with nothing to embed is E0405 too. Values are `Bytes`; `to_str()` costs nothing for text.
- The text is taken as it is: braces in the file do not start interpolation.
- Changing an embedded file changes the program, and the build cache sees it, because the contents are part of the generated C. `limen caps` lists the embed roots (`embed root ../assets`) and every embedded file with its size after the functions (`"embed_roots"` and `"embeds"` in `--json`).
- A function or variable named `embed` in scope is called as usual.

### Capabilities

| Capability | Method | Result |
| --- | --- | --- |
| `Stdout` | `print(s)` | `()`, writes `s` and a newline |
| `Stdout` | `write(s)` | `()`, writes `s` |
| `Stderr` | `print(s)`, `write(s)` | `()`, as `Stdout` does, to standard error: at once, never held in a group's order (section 10), after what stdout has buffered so far |
| `Clock` | `now_ms()` | `Int[ms]`, milliseconds since the Unix epoch |
| `Clock` | `now_ns()` | `Int[ns]`, nanoseconds since the Unix epoch: the same clock as `now_ms`, as finely as the system reads it (`clock_gettime`; in the playground, the browser's `performance` clock, which browsers round to tens of microseconds or more), for timing what takes less than a millisecond. It fits an `Int` until the year 2262 |
| `Clock` | `sleep(ms: Int[ms])` | `()`, waits that long (section 10); returns at once for zero or less |
| `Clock` | `zone_data(name)` | `Result[Bytes, IoError]`: the TZif file of the zone `name` (`"Europe/Madrid"`) in the system's time zone database, and for `""` that of the local zone (no bytes when the system sets none). The `time` module's `zone` and `local_zone` are built on it, and are what a program calls |
| `Clock` | `zone_name()` | `Str`: the local zone's name as the system gives it, `""` when it does not |
| `Rand` | `int(lo, hi)` | `Int` in `lo` up to but not including `hi`, every value equally likely; panics if `hi <= lo` |
| `Rand` | `float()` | `Float` in [0, 1) |
| `Rand` | `bytes(n)` | `Bytes`: `n` random bytes, for keys, tokens and UUIDs; a negative `n` panics |
| `Stdin` | `read_line()` | `Option[Str]`, without the newline (or `\r\n`); `None` at the end of input. Waiting for input parks the task; one task reads at a time, so tasks reading together each get whole lines |
| `Stdin` | `read_all()` | `Str`, the rest of the input |
| `Stdin` | `read(n)` | `Bytes`: the next `n` bytes of input, fewer only at its end (empty there, and when `n` is 0 or less). It waits as `read_line()` does, and shares its buffer, so the two can be mixed: a header line, then a body of a given length |
| `Stdin` | `ready()` | `Bool`: whether a read would not wait, because input is waiting to be read or has ended. It never waits itself; a program can drain what has already arrived before acting on it. Under WebAssembly it is always `true` |
| `Signals` | `stop_requested()` | `Chan[()]`, which closes at the first SIGTERM or SIGINT (section 10) |
| `Signals` | `on(name: Str)` | `Chan[()]`, which gets a `()` at each SIGHUP, SIGUSR1 or SIGUSR2 named (section 10) |
| `Env` | `get(name)` | `Option[Str]`; `None` if unset or not granted |
| `Net` | `get(url)` | `Result[HttpResponse, IoError]`: `status`, `headers` (`Map[Str, Str]`, lowercased names), `body`; http and https (section 10) |
| `Net` | `only(host)` | `Net`; `host` is what a `net` grant takes: `name`, `name:port`, `*.end`, a range of addresses or `*`, for UDP with `/udp` after it |
| `Net` | `connect(addr)` | `Result[Conn, IoError]`; `addr` is `host:port` |
| `Net` | `connect_tls(addr)` | `Result[Conn, IoError]`, a TLS connection whose certificate was verified for `host` |
| `Net` | `trusting(ca)` | `Result[Net, IoError]`: the same `Net`, whose TLS connections trust only the PEM certificates in `ca` (section 10) |
| `Net` | `presenting(cert, key)` | `Result[Net, IoError]`: the same `Net`, whose TLS connections present the PEM certificate `cert` with private key `key` when the server asks (section 10) |
| `Net` | `offering(protocols)` | `Result[Net, IoError]`: the same `Net`, whose TLS connections offer `protocols` (`List[Str]`) by ALPN (section 10) |
| `Net` | `udp(addr)` | `Result[UdpConn, IoError]` (section 10) |
| `Exec` | `run(program, args)` | `Result[ProcessOutput, IoError]`: `code`, `stdout`, `stderr` (section 10) |
| `Exec` | `start(program, args)` | `Result[Process, IoError]`: the program, running (section 10) |
| `Process` | `read()` | `Result[Str, IoError]`: what it has written to stdout; `""` at the end |
| `Process` | `read_full(n)` | `Result[Str, IoError]`: the next `n` bytes, fewer at the end |
| `Process` | `write(s)` | `Result[(), IoError]`: to its stdin |
| `Process` | `close_input()`, `stop()` | `()` |
| `Process` | `wait()` | `Result[ProcessOutput, IoError]`: its end, with the output not read yet |
| `Exec` | `replace(program, args)` | `Result[(), IoError]`: becomes `program`; returns only when it cannot be started (section 10) |
| `Exec` | `only(program)` | `Exec`; `program` is a name or `*` |
| `Exec` | `only_args(program, prefixes)` | `Exec` for `program` with arguments starting with one of `prefixes` (`List[Str]`, each one or more words separated by spaces), those the value already allows (section 9) |
| `Foreign` | `only(lib)` | `Foreign`; `lib` is a library name or `*` |
| `Foreign` | `allows(lib)` | `Bool`: whether calls into `lib` are granted |
| `Foreign` | `copy(p, n)` | `Bytes`: `n` bytes of C memory at `Handle` `p` (section 9) |
| `Listen` | `on(addr)` | `Result[Listener, IoError]` |
| `Listen` | `on_tls(addr, cert, key)` | `Result[Listener, IoError]` whose connections speak TLS; `cert` and `key` are PEM text |
| `Listen` | `offering(protocols)` | `Result[Listen, IoError]`: the same `Listen`, whose `on_tls` listeners agree by ALPN on the first of `protocols` the client offers (section 10) |
| `Listen` | `udp(addr)` | `Result[UdpListener, IoError]` (section 10) |
| `Listener` | `accept()` | `Result[Conn, IoError]` |
| `Listener` | `replace_certificate(cert, key)` | `Result[(), IoError]`: the certificate and key, as PEM text, for the connections that a listener from `on_tls` accepts from now on |
| `Listener` | `replace_certificates(list)` | `Result[(), IoError]`: the same for several, each a `Str` with a certificate and its key as PEM text, of which a client gets the one for the name it asks for (section 10) |
| `Listener` | `port()` | `Int` |
| `Listener`, `Conn` | `close()` | `()` |
| `Conn` | `read()` | `Result[Str, IoError]`; `""` when the peer closed |
| `Conn` | `write(s)` | `Result[(), IoError]` |
| `Conn` | `protocol()` | `Str`: the protocol TLS agreed on by ALPN, `""` for none (section 10) |
| `Conn` | `address()` | `Str`: the other side's, `ip:port` or `[ipv6]:port`; `""` once the connection is gone, and `127.0.0.1:0` in a test's network in memory |
| `Conn` | `read_within(clock, ms)`, `write_within(clock, ms, s)` | as `read` and `write`, but `Err(TimedOut("timed out after MS ms"))` once `ms`, an `Int[ms]`, passes while waiting on the peer; the connection stays usable. The wait is a timer in the scheduler, so it costs about nothing when data is ready |
| `UdpConn`, `UdpPeer` | `send(data)` | `Result[(), IoError]`; `data` is `Bytes`, sent as one datagram |
| `UdpConn` | `recv()` | `Result[Bytes, IoError]`: the next datagram |
| `UdpListener` | `recv()` | `Result[(Bytes, UdpPeer), IoError]`: the next datagram and its sender |
| `UdpConn`, `UdpListener` | `recv_within(clock, ms)` | as `recv`, with `read_within`'s deadline |
| `UdpListener` | `port()` | `Int` |
| `UdpPeer` | `address()` | `Str`: `ip:port` or `[ipv6]:port` |
| `UdpConn`, `UdpListener` | `close()` | `()` |
| `Fs` | `read(path)` | `Result[Str, IoError]` |
| `Fs` | `read_at(path, offset, n)` | `Result[Bytes, IoError]`: up to `n` bytes from `offset`, fewer at the end of the file and none past it, at most 64 MB at a time; for a file larger than memory, a piece at a time (the `stream` module folds over them). The file is opened for each call, so nothing stays open |
| `Fs` | `write(path, text)` | `Result[(), IoError]` |
| `Fs` | `append(path, text)` | `Result[(), IoError]`, creating the file if needed |
| `Fs` | `list(dir)` | `Result[List[Str], IoError]`, names sorted, without `.` and `..`; `""` is the granted directory |
| `Fs` | `make_dir(path)` | `Result[(), IoError]`; the parent must exist |
| `Fs` | `remove(path)` | `Result[(), IoError]`, a file, an empty directory or a symbolic link, wherever it points (what it points at stays); never the granted directory itself |
| `Fs` | `rename(from, to)` | `Result[(), IoError]`: moves a file or directory in one step, replacing what is at `to` (a file, or an empty directory); never the granted directory itself |
| `Fs` | `copy(from, to)` | `Result[(), IoError]`: copies the bytes and the permission bits (the executable ones with them), replacing what is at `to`. The copy is written under a temporary name beside `to` and renamed over it, so a copy that fails leaves `to` as it was |
| `Fs` | `touch(path)` | `Result[(), IoError]`: sets the modified time to now, creating an empty file if nothing is there |
| `Fs` | `set_executable(path, on)` | `Result[(), IoError]`: sets (`on` is `true`) or clears all three execute bits |
| `Fs` | `read_link(path)` | `Result[Str, IoError]`: the text of the symbolic link `path`, not followed; an error when `path` is not a link. The text is given even when the link points outside the granted directory or at nothing: it is only a path, and nothing outside is reached |
| `Fs` | `info(path)` | `Result[FileInfo, IoError]`, following links: `size` in bytes, `modified_ms` (an `Int[ms]` since the Unix epoch), `is_file`, `is_dir` |
| `Fs` | `exists(path)`, `is_dir(path)` | `Bool` |
| `Fs` | `under(dir)`, `read_only()` | `Fs` |
| `Fs` | `cached(max_bytes)` | `Fs`: the same directory and rights, whose `read` keeps the texts it gives in memory, `max_bytes` of them at most (those not read lately go first; a larger file is not kept). A read still looks at the file on disk and gives its text as it is then: a kept text is only used while the file has the same inode, size and times. A server's files are what it is for. The one change it can miss is one made by a program that has the file mapped into memory. `under` and `read_only` of it share what is kept; calling `cached` again starts an empty one |
| `Fs` | `full_path(path)` | `Result[Str, IoError]`: the absolute path, checked as for writing (the file need not exist, its directory must), with the directory part resolved to its real path, for handing to C or another program |
| `Fs` | `is_read_only()` | `Bool`; an ungranted `Fs` is read-only |
| `Ui` | `allows(what)` | `Bool`: whether `what` is granted, `"window"` or `"files"` |
| `Ui` | `folder(path)` | `Fs`: a folder the user picked in `ui.open_folder`, by its path; for any other it refuses everything |
| `Net`, `Fs`, `Listen`, `Exec`, `Env`, `Foreign` | `revocable()` | `(T, Revoker)`: a copy that the `Revoker` can withdraw (section 9) |
| `Revoker` | `revoke()` | `()`: withdraws the copy, what was narrowed from it, and closes the sockets opened through it |
| `Revoker` | `is_revoked()` | `Bool` |

A `Clock` says what moment it is and, through the system's time zone database, what that moment is called in a place: which is why zones need a `Clock` and not an `Fs`. `zone_data` reads only that database (`/usr/share/zoneinfo`, `/var/db/timezone/zoneinfo` on macOS, `/usr/lib/zoneinfo`, `/usr/share/lib/zoneinfo`, `/etc/zoneinfo`) and `/etc/localtime`, which the operating-system sandbox lets every program read; `name` is letters, digits and `/ _ - +`, never a path, and a file that is not a TZif zone file is refused, so nothing else the system keeps can be read through a `Clock`. The local zone is the one the `TZ` variable names when it is set (a name, with or without a leading `:`, or a path into the database), else `/etc/localtime`, as the C library reads them: `TZ` set but empty is UTC, and `:` alone or `/etc/localtime` leave it to `/etc/localtime`. `zone_name` reads the same variable, where `/etc/localtime` links to, or `/etc/timezone`; a `TZ` that is a POSIX rule rather than a name (`CET-1CEST,M3.5.0,M10.5.0/3`, `UTC0`) is given as it is, and `zone_data("")` is then an `Err`. A virtual clock (section 12) reads the same database: only its time is virtual. `limen caps` shows a function that loads a zone as taking `Clock`, like any other use of one.

`Rand`'s numbers and bytes all come from the operating system's cryptographically secure generator (`arc4random_buf` on macOS, `getrandom` on Linux, `/dev/urandom` where that is missing), read a buffer at a time, so they are fit for secrets: keys, tokens, passwords, nonces, and `shuffle` or `choice` built on `int`. Natively `int` gives about 380 million numbers a second. With `--seed N` they come from a fast deterministic generator (splitmix64) seeded with `N` instead, the same stream in both backends, so a seeded run repeats: for tests and simulations, never for secrets. `int` maps a seeded number into the range by its remainder, and an unseeded one without bias, by drawing again when the number falls in the uneven part.

## 12. Tests

```
fn add(a: Int, b: Int) -> Int { a + b }

test "adds small numbers" {
    assert_eq(add(2, 3), 5)
    assert(add(-1, 1) == 0)
}
```

- `test "name" { ... }` is a top-level item. Tests get no `root`, so by default they cannot do I/O; they can use groups and channels, and fakes through interfaces.
- A test can ask the runner for capabilities, by declaring them like parameters: `fs: Fs` is a fresh, empty, writable temporary directory, removed when the test ends, `clock: Clock` is the real clock, and `rand: Rand` is seeded, so it gives the same numbers every run (others with `limen test --seed N`). `clock: virtual Clock` asks for a clock on virtual time instead, `fs: virtual Fs` for files in memory, and `net: virtual Net` and `listen: virtual Listen` for a network in memory; `faults: Faults` makes those in memory fail (all below). `u: virtual Uart`, with a `device` the program declares, is one whose registers are in memory (section 4, Devices), and a test takes as many of those as it likes. `net: Net` and `env: Env` are the real ones, for tests against a server (below, Real servers). The others at most once each; anything else is E0306.

```
test "saves the config" (fs: Fs) {
    assert(save(fs, "app.conf", 3).is_ok())
    assert_eq(fs.read("app.conf"), Ok("3"))
}
```

### Virtual time

```
test "gives up after five seconds" (clock: virtual Clock) {
    let replies: Chan[Str] = channel(1)
    let got = group g {
        g.go(|| {
            clock.sleep(1min)                 // a reply that comes a minute later
            replies.send("late")
        })
        g.go(|| {
            select {
                r = replies.recv() => r ?? "closed",
                clock.after(5s) => "timed out",
            }
        })
    }
    assert_eq(got, ["timed out"])
}
```

- The clock is still a `Clock`, so the test passes it to the code under test as usual. `virtual` changes only where its time comes from, and is written only there, in a test's parameters. A `bench` is timed on the real clock and cannot take one (E0306).
- The clock starts at 2026-01-01T00:00:00Z: `clock.now_ms()` is `1767225600000ms` when the test starts, every run, and `clock.now_ns()` is that times a million.
- It does not move while any task of the test can go on. When every task is waiting (on `clock.sleep`, a `clock.after` arm, a group's deadline, a channel or a group), the clock jumps to the earliest timer and that timer rings: its sleep returns, its `select` arm is chosen or its group's deadline passes. Then the woken tasks run until every task is waiting again, and the next timer rings. So a test that sleeps for an hour finishes at once, and `now_ms` afterwards is exactly an hour later.
- Timers ring one at a time, in a fixed order: the earliest first, and of two set for the same instant, the one set first (a `sleep(5s)` started before a `select` with `clock.after(5s)` returns first, so a message it then sends wins). The next timer, even one due at the same instant, rings only once every task is waiting again. The tasks of such a test take turns on one thread in the order they become ready, so the same test does the same thing every run.
- Work does not take time: while a task computes, writes files or calls C, the clock stands still. The same holds for a task waiting on real I/O (a socket, stdin): no timer rings until it has its data, since only the outside world can wake it. A test cannot take the real `Net` or `Listen`, or `Stdin`, so in practice its tasks only ever wait on each other and on timers.
- When every task is waiting and no timer is set, nothing can ever wake one: the test fails with `all tasks are blocked (deadlock)`, as a program does.
- Only `limen test` runs code on virtual time, and only in tests that ask for it; `limen run` and `limen build` always use the real clock, as do tests that take `clock: Clock`.
- `limen test FILE` runs every test, each isolated, and prints `ok` (with the time it took) or `FAIL` with the panic message and location; it exits with status 1 if any test fails. The tests run as native code, built without optimisation (section 17); `--native`, the default, is still accepted.
- `--limit KIND=VALUE` holds each test's process to a limit (section 9, Limits): a test that goes over it fails, `limen test --limit memory=256MB --limit time=10s`. `--no-sandbox` runs the tests without the operating-system sandbox, for debugging.
- **Unchanged tests.** A test that passed is not run again while nothing it can reach has changed: `ok    add (unchanged)`, and the summary counts them, `15 tests, 0 failed, 11 unchanged (68ms)`. What a test reaches is its own body and every declaration its names lead to, with the bodies, in any file and in the packages used, along with what those files embed, `limen.toml` and `limen.lock`. A comment or a blank line is no change, and neither is an edit to a function that the test cannot reach.
  - **What always runs.** A test whose result something outside the program had a part in when it last ran: the real `Fs`, `Clock`, `Net`, `Listen` or `Env`, tasks on real threads (without a `virtual Clock`), random bytes of the system's, its time zones, TLS, SQLite, or the process's own statistics. So does a test that can reach a C function of a package's or the program's own, one that printed something, one that `--orders-time 30s` stopped before it had tried every order, and one that failed. `virtual` capabilities, `Rand` and `for all` inputs come from the seed and the program, and do not count.
  - **`--all`** runs every test. So do `--bench`, `--fuzz`, `--coverage` and `--target`, and `LIMEN_STAMP=off` or `LIMEN_CACHE=off` in the environment. Another `--seed`, `--limit`, `--orders`, compiler or environment variable of the build's starts afresh. The record is in the build cache, `tests/` beside `front/` (section 17), and when no test has to run the program is not built either.
- `--run TEXT` runs only the tests (and benchmarks) whose name contains `TEXT`. `--json` prints one JSON object instead, for tools and agents: `{"tests": [{"name", "ok", "unchanged"?, "message"?, "where"?, "seconds"}], "benches": [...], "passed", "failed", "seconds"}`; a test's own output is left out of it, and one that ran in many orders has `"orders"`, `"all_orders"` and, when it failed, `"order"` (below).
- Test names must be unique (E0106). Tests are type-checked by `limen check` and ignored by `limen run` and `limen build`.
- **The whole project.** `limen test` with no FILE tests every `.lmn` file under the directory of the nearest limen.toml at or above the working directory: every subdirectory, except those whose names start with `.` and those holding a limen.toml of their own (another package), links not followed, in sorted order. Each file is built and tested as `limen test FILE` would, as its own program, so a module's tests run too (when a file is loaded as another's module, its tests are left out). A test is named by its file, as the working directory reaches it, and its name: `ok    util/more.lmn: bang (2ms)`; one summary closes the report, `5 tests in 3 files, 1 failed (1.20s)`, and the status is 1 if anything failed. A file that does not check counts as one failure, `FAIL  examples/broken.lmn` with its count of errors, its diagnostics on stderr, and the other files are still tested; a diagnostic two files share, in a module both use, is said once. `--run`, `--json` and `--bench` work across the project: with `--json` each test and benchmark has a `"file"`, and `"errors"` lists the files that do not check, `{"file", "diagnostics"}` as `limen check --json` gives them. `--coverage` takes a FILE.

### Every order of the tasks

```
test "two workers, one total" for all orders {
    let total = atomic(0)
    group g {
        for _ in 0..<2 {
            g.go(|| {
                let seen = total.get()
                total.set(seen + 1)           // another task may have added to it since
            })
        }
    }
    assert_eq(total.get(), 2)
}
```

```
FAIL  two workers, one total
      assertion failed: 1 != 2
      --> total.lmn:11:5
      in order 2 of its tasks:
        the test starts task 1                total.lmn:5:13
        the test starts task 2                total.lmn:5:13
        task 1   reads an Atomic              total.lmn:6:28
        task 2   reads an Atomic              total.lmn:6:28
        task 2   sets an Atomic               total.lmn:7:17
        task 1   sets an Atomic               total.lmn:7:17
        the test reads an Atomic              total.lmn:11:15
```

- `for all orders`, after the name and the capabilities, runs the body again and again in one process, each time with its tasks taking turns in another order, until it has tried every order that can make a difference, or a run fails. `orders` is a word only there. It is for tests: a bench (E0003), a fuzz test and a property test or a test with a table of cases cannot have it.
- A task can lose its turn just before it starts a task; sends to, receives from or closes a channel; selects; uses an `Atomic` or a `Shared`; or uses the files or the network in memory; and wherever it waits. Values are never shared in any other way, so between two such places what a task does is its own, and the order there cannot matter.
- Two orders that differ only in steps that do not affect each other (two tasks that read one `Atomic`, or use two different ones) count as one, and only one of them is run. So the number of orders says how much the tasks depend on each other, and is often small: three tasks that each `add` to one `Atomic` have 6.
- The test runs on virtual time. Time moves when every task is waiting, and timers due at the same instant ring in every order. On the network in memory, a read that finds the bytes of several writes is also tried with only the first of them there.
- It fails as any test does, by a panic or `assert` in some order, and when every task of some order waits for ever: `all tasks are blocked (deadlock)`, with what each was waiting for. The steps that led there are printed, after the order has been made as plain as it gets: with as few turns taken from a task as still fail. A step on the network in memory shows the first line sent (`sends: POST /apis/batch/v1/namespaces/shop/jobs HTTP/1.1`), and steps inside the standard library that say nothing are only counted. `--json` gives them as `"order"`, a list of strings.
- The body starts afresh each time, so a test cannot take the real `Fs`, `Clock` or `Net`, or a device (E0306); their `virtual` ones, `Faults`, `Rand` (the same numbers in every order) and `Env` are fine. What it prints is shown once.
- It has to be the same test each time. A body that does something else in another run with the same order (one that keeps a count in a C library, say) fails with a message that says so.
- It gives up after 10,000 orders, or 5 million steps in all: the first half looks for every order in turn, and the second tries orders at random, which finds a bug far from the first ones sooner. Then the line reads `ok    transfer (10000 orders, not all, 950ms)`, in place of `(all 24 orders, 8ms)`; `--json` has `"orders": 10000, "all_orders": false`. `--seed` changes the random ones.
- `limen test --orders` does this to every test that could be written so, without changing it; the others run once, as usual. `--orders-time 30s`, or `--orders-time 100000x` for a count, sets how long it goes on for each test, `for all orders` ones too.
- On a board (`--target`) such a test runs once, in the order its scheduler takes.

### A network in memory

```
use http
use time

test "gives up on a slow API" (net: virtual Net, listen: virtual Listen, clock: virtual Clock) {
    let l = listen.on("api.internal:80") ?? panic("cannot listen")
    let _ = group g {
        g.go(|| http.serve(l, 1, |r| {
            clock.sleep(1min)
            http.text(200, "late")
        }))
        let r = time.within(clock, 5s, || http.get(net, "http://api.internal/"))
        assert(r.is_err())
    }
}
```

- `net: virtual Net` and `listen: virtual Listen` give a test a network that only it is on. They are ordinary `Net` and `Listen` values that hold every address, so the code under test, and `http`, `http2`, `websocket`, `grpc`, `postgres`, `mysql`, `redis` and `kube`, run on them unchanged; `only`, `revocable`, `trusting`, `presenting` and `offering` work as usual. No socket is opened and nothing outside the process is reached. The two are on the same network, and a test may take either alone.
- Any name can be listened on, `api.internal:443` as well as `127.0.0.1:0`. Connecting to a name nothing has listened on fails with `cannot resolve NAME`, and to a port nobody listens on now with `Connection refused`; an IP address and `localhost` always resolve. `localhost`, `127.0.0.1` and `[::1]` are one host, and a listener on `0.0.0.0` or `[::]` is reached there, not by other names. Port `0` picks the first free port from 49152. An address taken is `Address already in use`.
- TLS is real: `listen.on_tls` takes a certificate and `net.trusting` the authority to check it with, and a certificate for another name is refused.
- The test runs on virtual time, whether it takes `clock: virtual Clock` or not, so a timeout needs no waiting and a run repeats exactly. It cannot take the real `clock: Clock` as well, and a `bench` cannot take a virtual network (E0306). Data arrives as soon as it is written. A connection holds up to 256 KiB that has not been read; past that `write` waits for the reader.
- Waiting on this network is waiting on the test's own tasks. When a client and a server both wait for the other, the test fails with `all tasks are blocked (deadlock)` instead of hanging.
- A listener is closed once nothing will use it again, as a real one is: when a test only connects to it, `l.close()` at the end keeps it open until then.
- There is no UDP on it, so no `quic` or `http3`: `net.udp` and `listen.udp` return an error that says so.

### Files in memory

```
test "saves the settings" (fs: virtual Fs) {
    fs.write("app.conf", "port = 80\n") ?? panic("cannot write")
    assert_eq(fs.list(""), Ok(["app.conf"]))
}
```

- `fs: virtual Fs` gives a test an empty directory of its own that is kept in memory: nothing is written to the disk and nothing of the disk can be read. It is an ordinary `Fs` that may write, so the code under test runs on it unchanged, and `under`, `read_only` and `revocable` work as usual.
- It does what `fs: Fs` does, with the same rules for paths and the same errors in the same words. A message that names the whole path shows it from `/`, as in `/app.conf: Is a directory`. There are no symbolic links on it, as an `Fs` cannot make one, and `info` gives a directory the size 0.
- Modified times come from the test's clock: with `clock: virtual Clock` they are the same on every run. `virtual Fs` alone does not put a test on virtual time, so it can be taken beside `clock: Clock`.
- `full_path` returns an error, since a C library or another program could not open the file. Code that hands a path to one, as `sqlite` does, needs `fs: Fs`.
- A `bench` cannot take it (E0306): it would not measure the disk.

### Making them fail

```
test "a full disk keeps the old settings" (fs: virtual Fs, faults: Faults) {
    save(fs, "old") ?? panic("cannot save")
    faults.disk_space(2)
    assert(save(fs, "new").is_err())
    assert_eq(load(fs), Ok("old"))
}
```

`faults: Faults` breaks the files and the network a test has in memory, when the test says so. Only `limen test` gives one: `Root` has no such field. It is refused without a `virtual` `Fs`, `Net` or `Listen` beside it, and beside a real `fs: Fs`, which it could not break (E0306).

| Call | What happens from then on |
| --- | --- |
| `disk_space(bytes)` | the disk has that many bytes free: a write past them writes what fits and fails with `No space left on device`, and removing or replacing a file gives its bytes back. A `copy` that does not fit leaves `to` as it was |
| `fs(op, path, message)` | the operation `op`, an `Fs` method such as `"read"` or `"rename"`, fails on `path` with `Failed(message)` and does nothing; `exists` and `is_dir` give `false`. `"*"` is any operation or any path. The path is taken from the test's own `Fs`, also for one made with `under`, and either path of a `rename` or `copy` counts. An `op` that is no such method panics |
| `fs_at(n, message)` | only the `n`th operation from now fails, the next one being number 1 |
| `fs_count()` | `Int`: how many operations there have been |
| `refuse(addr)` | connecting to `addr` (`HOST:PORT`) is `Connection refused` |
| `reset(addr)` | the connections to `addr` that are open break, at both ends, with `Connection reset by peer`; later ones are not affected |
| `silent(addr)` | nothing sent on a connection to `addr` arrives, either way, nor does closing it, and a new connection is not answered: only a timeout ends the wait |
| `delay(addr, ms)` | what is sent on a connection to `addr` takes `ms`, an `Int[ms]`, of virtual time to arrive |
| `pieces(n)` | a read from a connection gives at most `n` bytes, which finds code that takes one read for a whole message |
| `clear()` | everything works again, and what a silence held back arrives |

With `fs_count` and `fs_at` a test can stop a save at each of its operations in turn and check what is left. A timer is what ends a silence, so code with no timeout fails the test with `all tasks are blocked (deadlock)`.

### Real servers

Some code is only tested by the server it talks to: a query by its database. A test asks for the real network with `net: Net`, and for environment variables with `env: Env`:

```
test "none is not an order" (net: Net, env: Env, rand: Rand) {
    let server = env.get("TEST_POSTGRES") ?? "postgres://postgres:postgres@127.0.0.1/postgres?sslmode=disable"
    postgres.scratch(net, rand, server, |address| {
        let db = postgres.connect(net, rand, address) ?? panic("no connection")
        setup(db) ?? panic("no tables")
        assert(add_order(db, "tea", 0).is_err())
    })
}
```

What they reach is written in limen.toml, or given with `limen test --grant net=HOST` and `--grant env=NAME`, which add to it:

```
[test]
net = "127.0.0.1:5432"
env = "TEST_POSTGRES"
```

- `[grants]` gives a test nothing, since it may name the servers the program uses in production. `net` and `env` are the only kinds a test can be granted.
- A test that asks for one that nothing grants is skipped, and says so: `skip  none is not an order (needs net=...: [test] in limen.toml, or --grant)`, then `4 tests, 0 failed, 1 skipped`. In `--json` it has `"skipped": true` and `"needs": "net"`. So a package's tests pass where there is no server. Once it is granted, a server that does not answer fails the test.
- Such a test runs in real time: `net: Net` beside `clock: virtual Clock` or `listen: virtual Listen` is E0306, and so is either in a `bench`.
- `postgres.scratch` gives each test a database of its own (section 19).

### Table tests

One test body can run over a list of cases, written out in place after `for`:

```
test "add" for (a, b, want) in [(1, 2, 3), (2, 2, 4), (-1, 1, 0)] {
    assert_eq(add(a, b), want)
}
```

- Each case is a test of its own: it runs isolated, and it is named by the test's name and the case's text, as in `add (2, 2, 4)`. A failure names the case, and `--run "add (2"` picks cases by their text.
- The pattern after `for` unpacks each case like `let` does: a name, `_`, or a tuple of those, nested as needed (`for (name, (input, want)) in [...]`).
- The cases must be a list literal with at least one case (E0003), so every case is known, and named, before anything runs. To share cases between tests, write the list twice or loop inside one test.
- Capabilities go before `for`: `test "save" (fs: Fs) for name in ["a.txt", "b.txt"] { ... }`. Each case gets its own fresh directory.
- The body is type-checked for every case. A problem shows once; when only some cases have it, a note names the case. Two cases with the same text are E0106.

### Property tests

A test can state what holds for every value of some types, rather than for cases written out. The runner makes the values up:

```
test "reverse twice" for all (xs: List[Int]) {
    assert_eq(xs.reverse().reverse(), xs)
}

test "points" (fs: Fs) for all (p: Point, name: Str) {
    ...
}
```

- `for all (name: Type, ...)` after the name (and the capabilities) names the inputs. Each needs a type (E0008), none can be `mut`, there is at least one, and a bench cannot be a property test (E0003). It cannot be a table test at once.
- An input's type must have a shape (section 19, `shape`): `Int`, `Float`, `Bool`, `Str`, `Bytes`, fixed-width integers, `List`, `Map`, `Option`, `Result`, tuples, and structs and enums that `@derive(shape)`. Anything else is the error `shape.of()` gives, at the inputs.
- The body runs for 100 inputs. They start small and grow: about the first third are small values (short lists, small numbers), the rest larger, with edge values (0, -1, the largest `Int`, empty strings, multi-byte characters) mixed in. Floats are finite.
- When the body fails (a failed `assert`, or any panic), the runner shrinks the input: it tries smaller values (shorter lists, numbers nearer 0, earlier variants) and keeps any that still fails, until none is smaller. The test fails with the smallest failing input, written as Limen, the case it was found in and the panic's message, at the test's name: `property failed for xs = [0, 0] (case 24 of 100): assertion failed: 1 != 2`.
- The inputs come from a seed, so a run repeats: the same inputs, the same failure. The seed is 0 unless `limen test --seed N` gives another, which also seeds every test's `rand: Rand`.
- A property test is built as a test that takes `rand: Rand` (unless it takes one) and calls the standard library's `prop.check` (section 19), so a file with one uses `prop` and `shape` without writing it.

### Fuzz tests

A property test tries values at random. A fuzz test also learns from its runs: it keeps the inputs that reach new code and changes those again, which finds what 100 random values do not, such as the one header that makes a parser panic.

```
fuzz "parse" for all (s: Str) from ["a=1", "a = \"b\""] {
    if let Ok(doc) = parse(s) {
        assert_eq(parse(doc.to_str()), Ok(doc))
    }
}
```

- `fuzz "name" (caps) for all (name: Type, ...) from [seed, ...] { ... }` is a top-level item like `test`. The capabilities and the inputs are a property test's, with the same rules; `for all` is required. `from` is optional and lists inputs to start from, in place: values of the input's type, or a tuple with one part for each input when there are several. Anything else is E0003, or a type error at the seed.
- **`limen test`** runs a fuzz test as a test: on the inputs `from` lists, then on the inputs saved beside the file (below), then on 100 inputs as a property test. That is about as quick as a property test, and repeats.
- **`limen test --fuzz`** runs the tests, then fuzzes each fuzz test that passed, for 10 seconds each. `--fuzz-time 1m` gives another time, and `--fuzz-time 1000x` a count of inputs; either implies `--fuzz`. `--run TEXT` picks the tests. It works on one core per worker, on as many as the machine has (`LIMEN_JOBS=N` for N); with a count it uses one worker, so with `--seed N` it repeats. Without `--seed`, each run takes a new seed. `--bench` and `--coverage` are refused beside it.
- **How it looks.** The program is built optimised, and its C says which branches run and which numbers and texts it compares (the C compiler's `-fsanitize-coverage`, in gcc and clang). The program's own code and the standard library's Limen code are followed, the C runtime is not. An input that ran a branch no other had, or ran one more often, or for which a comparison of numbers came out less, equal or greater for the first time, is kept, and the next inputs are made by changing kept ones: a value changed a little, a part taken from another input, or a number or text the program compared put in. Inputs change as values of their types, so every one is well formed. The kept inputs, the corpus, are written to the build cache, and the next run starts from them.
- **What fails.** A failed `assert`, any panic, a stack overflow, a crash, and an input that takes more than 10 seconds. A panic's input is made smaller while it still fails, as a property test's is. The input is then saved in `testdata/fuzz/FILE/NAME/` beside the program, where FILE is the file's name without `.lmn` and NAME the test's, with `_` for a space and `%XX` for other characters but letters, digits, `-` and `_`. From then on `limen test` tries it first; commit it with the fix.

  ```
  FAIL  behind a word
        fuzz test failed for s = "magicabc=" (input 5120): boom
        --> conf.lmn:10:6
        saved in testdata/fuzz/conf/behind_a_word/0a59755119c894cf: `limen test` tries it from now on
  ```

- **Saved inputs** are files to read and to write by hand, under any name. When the test has one input and it is `Str` or `Bytes`, the file is that text or those bytes. Otherwise each line is an input, `xs = [0, 0]`, in the order the test names them, as Limen writes the value. A file that is not one of the test's inputs, because the inputs have changed since, fails the test, which says so.
- Every input runs in the same process, so a fuzz test that takes `fs: Fs` sees the files earlier inputs left, and its virtual clock goes on.
- A passing test's line says how many inputs it ran, how many a second, and how many were new: `fuzz  parse   412345 inputs   41234/s   87 new (10.0s)`. Progress goes to stderr every 3 seconds. With `--json`, `--fuzz` adds `"fuzz": [{"name", "ok", "inputs", "new", "seconds"} or {"name", "ok", "message", "where", "saved"?}]`.
- A fuzz test counts as a test, so its name must be unique among tests (E0106).

### Examples in comments

A fenced block in a `//` comment is an example, and `limen test` runs it as a test:

```
// Joins the parts with `sep`:
//
// ```
// assert_eq(join(["a", "b"], "-"), "a-b")
// ```
pub fn join(parts: List[Str], sep: Str) -> Str {
    parts.join(sep)
}
```

- A block opens with a comment line holding just ```` ``` ```` (or ```` ```limen ````) and closes at the next such line; every line between is a `//` line, whose text after the `//` is the code. A fence naming another language (```` ```sh ````) is only text. A block that is not closed before the comment ends is E0003.
- The code is a test's body: statements, checked with `assert` and `assert_eq`, with the file's items in scope, private ones too. It is parsed and type-checked where it is written, so `limen check` reports a mistake in an example at its line in the comment.
- An example in the doc comment of an item (section 2) is named `example: NAME` for it, `example: NAME 2` for its second; any other is `example`. `--run example` runs only examples.
- Only the file being tested has its examples run, as only its tests run; `limen test` with no FILE covers every file. `limen doc` shows a fenced block as code.

### Benchmarks

```
bench "sum to 100" {
    let mut t = 0
    for i in 0..<100 {
        t = t + i
    }
    t
}
```

- `bench "name" { ... }` is a top-level item like `test`, and can take `fs: Fs` and `clock: Clock` (never `virtual`) the same way (one directory for the whole run). Its body is one operation.
- `limen test FILE` skips benchmarks. `limen test FILE --bench` runs the tests and then every benchmark, always as native code: each benchmark runs in its own process, first once, then with more and more iterations (at most 100 times more per round), until one round takes at least the time budget, one second by default. `--bench-time 200ms` (or `2s`, `1m`) sets the budget, and `--bench-time 100x` runs exactly 100 iterations.
- It reports the iterations of the last round, the time per operation, and the runtime's allocations per operation (strings, lists, maps, closures and other objects made, whether or not they were freed). A panic fails the benchmark like a test.
- The value of the body's last expression is passed to `keep`, so the C compiler cannot drop the work that made it. Inside a loop, call `keep(x)` on values that are otherwise unused. A constant result (`1 + 2`) is still computed at compile time, as in any program, and a pure call whose arguments do not change in a loop is made once (section 14): vary the arguments to time each call.
- Benchmark names must be unique among benchmarks (E0106); a test and a benchmark may share a name.

## 13. How values print

String interpolation and `to_str()` use these rules. At the top level a `Str` prints raw; inside a container it prints quoted, with `"`, `\`, newline, tab, `\r` and `\b` escaped and every other byte outside 32 to 126 as `\ddd`, three decimal digits.

| Value | Prints as |
| --- | --- |
| `Int` | decimal |
| `Float` | `2.0` if integral and below 10^16 in magnitude, else 15 significant digits (`0.333333333333333`); NaN prints as `nan`, the infinities as `inf` and `-inf` |
| `Bool` | `true` / `false` |
| `()` | `()` |
| `List`, `Array` | `[1, 2, 3]` |
| `Simd` | `simd([1, 2, 3, 4])` |
| struct | `Pair { first: 1, second: "a" }` |
| enum | `None`, `Some(3)`, `Rect(2.0, 3.0)` |
| function | `<fn>` |
| capability | `<Net>` |
| `secret.Secret` | `***`, and by itself in a string it is error E0201 (section 19, secret) |

A value in a union prints as it would by itself.

## 14. Optimizations that affect observable behavior

The native backend may run a chain like `xs.filter(p).map(f).fold(z, g)` as one fused loop, interleaving the stages per element. It does this only when the earlier stages are pure closure literals, which capture no capability (nor a value holding one, section 9) and no function, except one held in a variable that is never reassigned and was given a pure closure literal or a top-level function (`let inc = |x| x + 1`, then `xs.map(|x| inc(x)).filter(...)`). The only observable difference is **which panic happens first** when more than one stage would panic. Everything else (results, output order, values) is the same.

Other uses of purity change nothing a program can observe. A pure call (to a pure function, or a built-in method such as `split` or `to_upper`, or to a function that is pure if its function arguments are, section 9, given closures made from pure functions: a closure literal capturing no capability and no function, or a top-level function) gives the same result for the same arguments, so:

- **In a loop**, a pure call whose arguments do not change in the loop is made the first time it is reached, and later iterations reuse its result. A loop that runs zero times never makes the call, a call under an `if` runs only once the condition holds, and a call that panics or never returns does so at the same point as before.
- **In a block**, a second call with the same arguments, where nothing they name was reassigned or changed in between, reuses the first call's result.
- **A loop over the pieces of a text**, `for w in t.split(" ")` or `for l in t.lines()`, with the separator written out, cuts one piece a round and never makes the list. So does one over a variable that holds the list, if the loop is all that uses it.
- **A list that is only pushed to and joined**, `parts.push("w{i}")` in a loop and then `parts.join(" ")`, with the separator written out, is one text that grows: the list and its pieces are never made.

A call with a `mut` argument (section 4) writes to the caller's place, so it is never reused or kept, in a loop or a block, whatever the function, and it counts as a change of that place for the calls around it.

Results are never remembered across calls: write a cache yourself, as a `Map` you pass along, where one is worth it. Nor is a call run while the program compiles, beyond what the C compiler does itself, unless its function says so.

### Functions the compiler runs

`@const` on a function asks the compiler to run it, once, while the program compiles. Its value is part of the program, as a string literal is, and a call gives that value:

```
@const
fn squares() -> List[Int] {
    (0..<256).map(|n| n * n)
}

fn load() -> Result[Config, Str] {
    json.decode(embed("config.json"))
}

@const
fn config() -> Config {
    match load() {
        Ok(c) => c,
        Err(e) => panic("config.json: {e}"),
    }
}
```

The first is a table that costs nothing when the program runs. The second is a file read with `embed` and checked while the program compiles: a wrong one is a build that fails, not a program that does.

- **What may be marked.** A function with no parameters and no type parameters, other than `main`, whose result is data: a function, a capability, a channel, an `Atomic`, a `Shared` or a `dyn` value anywhere in its type is E0162. With no parameter it has no capability (section 9), so nothing it does can be seen or can depend on when or where it runs. A result of `()` is fine: such a function only checks, with `assert`.
- **What it may do.** Anything a pure function may, calling any function and any module, but tasks, channels, `select` and C (E0163 when it comes to one of them).
- **The value** is the one a call would have given had the program run the function, bit for bit. It is shared, not built again: a call takes the same time however large the value is, and a copy that is then changed leaves it as it was, as with any value (section 5).
- **A panic is an error** (E0163), with its message and where it happened. It is one even if nothing calls the function: every `@const` function of the program and its modules is run, by `limen check` as well as by a build. The editor runs them when a file is saved.
- **One may call another**, which is run first; a value that depends on itself is E0163.
- **Limits.** A count, not a time or an amount of memory, so that a program compiles on every machine or on none: each function has 5,000,000 steps, where a step is about one operation, and one on a whole text, list or map counts by its size, and 1200 calls inside one another; and its value may have 1,000,000 parts (numbers, texts, structs, entries) and 16 MiB of text. Past one of them is E0163. A later release may raise a limit, and never lowers one.
- **Platforms.** It is run as part of the program for the platform it is built for, so `platform.os` in it is that platform, also when `--target` names another one than this machine. `limen check` runs it as for this machine.

Without `@const` the same function gives the same value when it is called; the attribute changes only when the work is done, and when a panic is found.

## 15. Errors

Every diagnostic has a stable code. `limen explain CODE` prints its explanation, and `limen check --json` emits code, span, notes and an auto-fix when there is one. Codes starting with W are warnings: they are printed, but the program still builds and runs. Codes starting with L are warnings too, and only `limen lint` and `limen check --strict` report them. A development build (`build --dev`, `run`, `test`) prints no warnings.

| Code | Meaning |
| --- | --- |
| W0001 | a renamed built-in method (`map_err`, now `map_error`) |
| W0002 | a `match` arm, or an alternative of an or-pattern, that can never match |
| W0003 | a use of a `@deprecated` item from another file |
| W0006 | a file's own method on a built-in type that hides a built-in method added later (section 20) |
| W0007 | a tagged query that `[sql]` in limen.toml asks to check and that the check cannot read (section 19, Queries checked against the tables) |
| W0008 | a `todo()`: code still to be written, with the type of what goes there |
| L0001-L0007 | `limen lint` (section 17) and `limen check --strict`, never plain `limen check`: a variable never used, a `Result` never used, a capability parameter never used, a `match` that `?` would say, a name that shadows another and is not made from it, a `match` that `if let` or `let ... else` would say, a call whose literal arguments make its `requires` false |
| E0001-E0011 | lexing and parsing: bad character, unclosed string, unexpected token, missing newline, integer too large, bad escape, empty interpolation, untyped parameter, misshapen multi-line string, nested more than 256 deep (brackets, blocks, arguments, unary operators, interpolations, type arguments and sub-patterns inside one another; a chain such as `a + b + c`, `x.f().g()`, `x \|> f` or an `else if` ladder is not nesting), a chain of more than 50,000 links |
| E0101 | unknown name (with a suggestion) |
| E0102 | unknown type, or a struct pattern naming something that is not a struct |
| E0103 | unknown field |
| E0104 | unknown or ambiguous variant |
| E0105 | unknown method |
| E0106 | defined twice, a type named like a built-in type or capability, or a field set or matched twice |
| E0107 | wrong number of arguments |
| E0108 | not callable |
| E0109 | wrong number of type arguments |
| E0110 | misplaced `self`, a method on a type that cannot have them, or a `pub` method on a built-in type |
| E0111 | a type does not satisfy an interface, its `mut` markers included |
| E0112 | a value that cannot become `dyn` |
| E0113 | a map key type that is not `Int`, `Str`, `Bytes`, `Bool`, or a tuple, struct or enum of them |
| E0114 | a struct that contains itself by value |
| E0115 | `return`, `?`, `break` or `continue` that would leave a `defer` or `errdefer` body |
| E0117 | a struct or enum that holds itself with type arguments that grow at each level (`Nested[T]` holding `Nested[List[T]]`) |
| E0118 | a generic function that calls itself with type arguments that grow at each call (`f[T]` calling `f([x])`) |
| E0119 | an operator on a program's own type whose method has the wrong shape or is not pure (section 5) |
| E0120 | an ambiguous name promoted from two embedded structs at the same depth |
| E0121 | embedding something that is not a struct |
| E0122 | a named argument that names no parameter, names one twice, comes before a positional argument, or is given to a callee without parameter names |
| E0123 | a parameter's default that is not a constant, uses the function's type parameters, or is on a `mut` parameter |
| E0124 | two fields of a struct, or two variants of an enum, with the same key (`@key("key")`, or the name), or with the same number (`@field(n)`); a field whose key is the member that an enum with `@tagged` adds |
| E0125 | an unknown attribute |
| E0126 | an attribute where it may not go; a variant of an enum with `@tagged` that holds something other than one struct |
| E0127 | an attribute given twice on one declaration |
| E0128 | an attribute's arguments of the wrong kind or count |
| E0129 | an `@encode` or `@decode` function of the wrong shape, a second one for a type, two representations for one type, or a representation that holds its type |
| E0130 | a field's key written `as "key"`, the old form of `@key("key")`, which is no longer read |
| E0131 | a name `@derive` does not have |
| E0132 | a `@derive` the type cannot have: a field without `==`, an order, a map key's form, a default or a shape (one whose type has a field private to another module included) |
| E0133 | a `default()` or a `shape.of()` whose type is not known, or has no `@derive(default)` or `@derive(shape)`, or a `shape.of()` of a type with a field private to another module |
| E0134 | a `yield` where no generator can take it (a function that does not return `Iter[T]`, a closure, a `defer` or `errdefer` body, a `group`, after a `defer` or `errdefer`), `return value` in a generator, or a generator with a `mut` parameter |
| E0140 | a literal outside the range of the refined type, or distinct type with a `where`, expected where it is written (`let p: Port = 0`) |
| E0141 | a distinct type made of anything but a number type, `Str`, `Bool` or `Bytes`; or a refined type that is not one: a base other than `Int`, a fixed-size integer type or `Str`, type parameters, `len` or `matches` on an integer or neither on a `Str`, a pattern that is not one, an empty range, or one outside the base type |
| E0142 | a contract's condition that does more than compute: it reads a parameter holding a capability, a function or a channel, or uses `?`, a `mut` place or tasks; a foreign function's reads an `Out` or a callback; a type holding a capability, a function or a channel used for an interface whose contracts read `self` |
| E0143 | `old(...)` outside an `ensures`, nested, or reading no `mut` parameter; a parameter named `result` in a function with an `ensures` |
| E0144 | an `ensures` on a generator |
| E0145 | `without`, `only` or `optional` with something that is not a struct a type can be made from |
| E0150 | a format spec in an interpolation that does not parse, or asks the value for what its type does not have (`{n:.2}` on an `Int`, `{s:x}` on a `Str`) |
| E0151 | a value in a tagged string that the tag does not take and that cannot be lifted into the type it takes, or a tag whose value type is not known |
| E0160 | an item for fewer platforms than the code using it runs on, outside a branch narrowed to them (section 4, Platforms) |
| E0161 | declarations of one function for different platforms with different signatures |
| E0162 | `@const` on a function that takes parameters or type parameters, on `main`, or on one whose result is not data (section 14) |
| E0163 | a `@const` function that gave the compiler no value: it panicked, went past a limit, used tasks, channels or C, or depends on itself (section 14) |
| E0164 | not a unit of measure, or one that cancels out (section 4) |
| E0165 | a `unit` declaration that is not one: built in, counted in itself, less than 1 or too large (section 4) |
| E0166 | a `bits` type that is not one: a base other than `UInt8` to `UInt64`, no fields, two that share a bit, one past the end, or one of a type that bits cannot be (section 4, Bits types) |
| E0167 | a number written for a field of a `bits` type that has more bits than the field |
| E0168 | a union, `A \| B`, with a member that cannot be in one, two types of one name, or more than 16 members (section 4) |
| E0169 | something a microcontroller or a virtual machine has not, in a program for one (section 17, Microcontrollers, Virtual machines), or `root.chip` in a program for a computer |
| E0170 | a `device` or `chip` that is not one: a register that overlaps another, is not at a multiple of its size or is of a type a register cannot hold; or a device used as a struct; or an interrupt whose number is taken or that the board has not (section 4, Devices, Interrupts) |
| E0171 | a function that runs in an interrupt and takes memory, waits, or calls what is not known where it is given (section 4, Interrupts) |
| E0172 | a query that the database would refuse, or whose rows do not fit what they are read into, by the tables `[sql]` in limen.toml names (section 19, Queries checked against the tables) |
| E0173 | a `@must_finish` value that some way through the program leaves unfinished, or that is dropped (section 4, Values that must be finished) |
| E0174 | a `@must_finish` value used after it is finished, or that may be finished twice; one that is lent, finished; a cleanup that uses one without finishing it |
| E0175 | a call not shown to keep a `requires`, in a function marked `@proven` or with `limen check --prove` (section 4, Contracts) |
| E0176 | a function not shown to keep its own `ensures`, in the same places |
| E0177 | a `@must_finish` value where it could be copied or dropped, or taken apart outside the file of its type |
| E0180 | the type after a variant's `->` is not the enum itself, or has a type parameter inside another type (section 4, Variants that fix a type) |
| E0181 | a pattern for a variant that the value's type cannot have, or whose type is not known where the variant says something of it (section 4) |
| E0182 | an effect that could outlive its `handle`: stored, returned, sent, given to a task, or used in a closure that may be kept (section 4, Effects) |
| E0183 | a `handle` that does not answer each operation of an effect once, or answers something that is not an effect (section 4, Effects) |
| E0184 | `return` or `?` leaving a `handle`, a `stop` outside an arm, or a variable changed on one side of a `handle` and used on the other (section 4, Effects) |
| E0185 | a handler that reads a name which the path of its route does not have (section 19, http) |
| E0201 | type mismatch |
| E0202 | misuse of `?` |
| E0203 | `if` without `else` produces a value |
| E0204 | non-exhaustive `match`, or one without an arm for the variants another module's enum may gain |
| E0205 | assignment to something immutable |
| E0206 | missing struct field, in a literal or in a struct pattern without `..`; a pattern for another module's struct that needs `..` |
| E0207 | type unknown here |
| E0208 | `break`/`continue` outside a loop, or with a label no loop around has |
| E0209 | invalid assignment target |
| E0210 | the alternatives of an or-pattern bind different names, or a name with different types |
| E0211 | a tuple assignment whose right side is not a tuple of as many items |
| E0212 | a type `json`, `sql` or `protobuf` converts that is not known where it is used, or has no JSON, row or protobuf form (for protobuf, a struct field without `@field`), or one converted the way its `@encode`/`@decode` functions do not go, or a struct with a field private to another module |
| E0213 | an argument whose `mut` marker does not match its parameter: `mut` where the parameter is not `mut` (or the callee has no `mut` parameters), or none where it is; for a closure or function value, the parameter as its type marks it |
| E0214 | `mut` places of one call that overlap, or another argument of the call changing one of them |
| E0215 | a method declared `mut self` used as a value instead of called |
| E0216 | the `else` of a `let ... else` can reach its end instead of leaving |
| E0301 | no longer reported: capabilities can be stored in fields (section 9) |
| E0302 | ambient I/O name such as `print` |
| E0303 | bad `main` signature |
| E0304 | no longer reported: functions can be stored in fields (section 4) |
| E0305 | channel, `Atomic` or `Shared` stored in a field, or in a type argument of a struct or enum |
| E0306 | a test parameter that is not `fs: Fs`, `fs: virtual Fs`, `clock: Clock`, `clock: virtual Clock`, `rand: Rand`, `net: virtual Net`, `listen: virtual Listen`, `faults: Faults`, `net: Net`, `env: Env` or a virtual device (section 4, Devices); the real `Net` in a test on virtual time; the real clock beside a virtual network; `faults: Faults` with nothing in memory to break; a bench that takes something `virtual`; or a test `for all orders` that takes the real `Fs`, `Clock` or `Net`, or a device |
| E0310 | misuse of a group handle |
| E0311 | `return` or `?` leaving a group |
| E0312 | the function given to a `Shared` value's `update` can wait (a channel, `select`, `group`, `sleep`, stdin, a socket, a program, or another `Shared`) |
| E0320 | a dependency takes a capability limen.toml does not grant it (in its parameters or those of a closure it writes, on a channel, or through its bounds' methods, those of what it is given for a bounded type parameter too), or reaches a C library its caps do not name; or one that is not trusted calls C, or declares a device or a chip; or a module of the program takes what its line in `[modules]` does not let it |
| E0321 | malformed limen.toml (a dependency's too), an embed root that is not a directory, a dependency's limen.toml that declares embed roots or names a directory outside its repository, a name in `[caps]` or `[trust]` that no package has, a line of `[modules]` that names no file or directory, or a line of `[sql]` that names no SQL |
| E0322 | a git dependency could not be fetched |
| E0323 | limen.lock does not match: a malformed line, a dependency whose files changed, or a package the program does not list that comes from another repository |
| E0324 | a trusted dependency calls a C library that limen.lock did not record |
| E0325 | the packages of the program ask for versions, or sources, of one package that do not fit together |
| E0326 | packages that depend on each other in a circle |
| E0327 | a package asks for an edition, or a release of Limen (`limen` in limen.toml), newer than this compiler (section 20) |
| E0330 | a foreign function signature with a type that cannot cross to C (a `mut` parameter of another type than an integer type, `Float`, `Bool`, `Handle` or a C struct, or in a callback, included), too many parameters, or a bad library name |
| E0331 | a foreign function used as a value instead of called |
| E0332 | a callback passed to C that is not a top-level function |
| E0333 | a foreign function given a `Foreign` narrowed with `only` to other libraries |
| E0334 | an `@export` function JavaScript could not call: a type that does not cross, a capability a page does not have, a type or `mut` parameter, or a name used twice |
| E0401 | module not found, or a qualified name without `use` |
| E0402 | item, field or method is not `pub` |
| E0403 | module has no such item |
| E0404 | module name used as a value |
| E0405 | an embedded file outside its package (and, for the program's own files, its embed roots), missing, or not UTF-8 for `embed` |
| E0406 | a literal of another module's struct that may gain fields |

A **panic** (integer overflow, division by zero, a negative shift count, index out of range, a missing map key, `panic(...)`, `todo()`, no matching arm) stops the code that hit it:

- Inside `catch(|| ...)`, the panic ends the closure and `catch` returns `Err(message)`. Otherwise it returns `Ok(value)`.
- Inside a task, the panic ends only that task; the other tasks of its group run to completion. When the group finishes, it passes the first panic (in the order the tasks were started) on to the code that ran the group, where a `catch` can handle it.
- Anywhere else, it prints `panic: message` and the source location to stderr, and the program exits with status 1. A deadlock always ends the program.
- Running out of stack (recursion too deep) is not a panic that can be caught. Natively each stack ends in a guarded region, and reaching it prints `panic: stack overflow` and which stack ran out (main's or a task's, with its size) to stderr and exits with status 1. Deep non-tail recursion that fits in `main`'s 1 GB can overflow a task's 8 MB, so recursion as deep as the input is long belongs in `main` or in a loop; `LIMEN_STACK_KB` gives tasks more. This is about the program's own recursion: dropping, printing, comparing, ordering, hashing and sharing a value take constant stack however deep it is (section 8).

```
let r = catch(|| parse_config(text))      // Result[Config, Str]
match r {
    Ok(cfg) => run(cfg),
    Err(msg) => out.print("bad config: {msg}"),
}
```

A panic unwinds the stack up to the boundary: everything the abandoned code owned is freed, including values made before the boundary and moved into it, so a loop that catches a panic on every iteration does not grow. Even so, `catch` is for keeping a program alive through bugs, such as a server answering 500 for one request, not for ordinary control flow; use `Result` and `?` for errors you expect.

## 16. Grammar

EBNF. `NL` is a newline, as described in section 2. `UPPER` is an `IDENT` that starts with a capital letter. A character-level version for constrained decoding, with the newline rules spelled out, is in [grammar/limen.gbnf](grammar/limen.gbnf). `{ x }` means zero or more, and `[ x ]` means optional.

```
program    = { "use" IDENT | { attr } [ "pub" ] ( fn | struct | enum | interface | effect | alias | unit ) | test | bench | fuzz | foreign } ;
attr       = "@" IDENT [ "(" literal { "," literal } ")" ] ;   (* no space after "@"; section 4 lists the set *)
           | "@derive" "(" IDENT { "," IDENT } [ "," ] ")" ;   (* before a struct or an enum *)
literal    = STRING | INT | "true" | "false" ;  (* a STRING on one line, without interpolation *)
alias      = "type" IDENT [ generics ] "=" ( [ "distinct" ] type [ "where" refine ] | made ) ;
made       = "optional" type [ pick ] | type pick ;   (* section 4, Structs made from another; an attr may stand before its "type" *)
pick       = ( "without" | "only" ) IDENT { "," IDENT } ;
unit       = "unit" IDENT [ "=" [ INT ] uname ] ;
uname      = IDENT [ "." IDENT ] ;
units      = [ "1" "/" ] upower { ( "*" | "/" ) upower } ;
upower     = uname [ "^" INT ] ;
refine     = [ "len" ] range [ "," "matches" STRING ] | "matches" STRING ;   (* section 4; a STRING on one line, without interpolation *)
range      = bound ( ".." | "..=" bound | "..<" bound ) | ( "..=" | "..<" ) bound ;
bound      = [ "-" ] INT ;
foreign    = "foreign" STRING "{" { { attr } [ "pub" ] [ "blocking" ] "fn" IDENT "(" [ fnparams ] ")" [ "->" type ] ( NL | ";" ) } "}" ;
interface  = "interface" IDENT [ generics ] "{" { "fn" IDENT "(" [ "mut" ] "self" { "," fnparam } ")" [ "->" type ] ( "," | NL ) } "}" ;
effect     = "effect" IDENT [ bgenerics ] "{" { "fn" IDENT "(" "self" { "," param } ")" [ "->" type ] ( "," | NL ) } "}" ;
test       = "test" STRING [ "(" [ tparams ] ")" ] [ "for" ( IDENT | tuplepat ) "in" "[" expr { "," expr } [ "," ] "]" | forall | "for" "all" "orders" ] block ;
forall     = "for" "all" "(" param { "," param } [ "," ] ")" ;
fuzz       = "fuzz" STRING [ "(" [ tparams ] ")" ] forall [ "from" "[" expr { "," expr } [ "," ] "]" ] block ;
bench      = "bench" STRING [ "(" [ params ] ")" ] block ;
fn         = "fn" IDENT [ bgenerics ] "(" [ fnparams ] ")" [ "->" type ] { ( "requires" | "ensures" ) expr_ns } block ;
bgenerics  = "[" IDENT [ ":" bound { "+" bound } ] { "," IDENT [ ":" bound { "+" bound } ] } "]" ;
bound      = IDENT [ "." IDENT ] [ "[" typearg { "," typearg } "]" ] ;   (* an interface, with its arguments *)
generics   = "[" IDENT { "," IDENT } "]" ;
params     = param { sep param } [ "," ] ;
param      = IDENT ":" type ;
fnparams   = fnparam { sep fnparam } [ "," ] ;
fnparam    = [ "mut" ] IDENT ":" type ;          (* not in a test's parameters *)
tparams    = tparam { sep tparam } [ "," ] ;
tparam     = param | IDENT ":" "virtual" ( "Clock" | "Fs" | "Net" | "Listen" ) ;   (* a clock on virtual time, files or a network in memory *)
struct     = "struct" IDENT [ bgenerics ] "{" [ field { sep field } [ sep ".." ] [ "," ] | ".." [ "," ] ] "}" ;
field      = { attr } [ "pub" ] IDENT ":" type { attr }   (* the attributes after it on the type's line *)
           | [ "pub" ] [ IDENT "." ] UPPER [ "[" typearg { "," typearg } "]" ] ;   (* an embedded struct *)
enum       = "enum" IDENT [ bgenerics ] "{" [ variant { sep variant } [ sep ".." ] [ "," ] | ".." [ "," ] ] "}" ;
variant    = { attr } IDENT [ "(" type { "," type } ")" ] [ "->" type ] { attr } ;   (* on the variant's line *)
type       = type1 { "|" type1 } ;               (* a union; the first "|" on the same line *)
type1      = "dyn" bound                          (* an interface value *)
           | "(" type "," type { "," type } ")"     (* a tuple *)
           | IDENT [ "." IDENT ] [ "[" typearg { "," typearg } "]" ]
           | numtype "[" units "]"                  (* a number with a unit; numtype is Int ... UInt64, Float, Float32 *)
           | "(" ")"
           | "fn" "(" [ ptype { "," ptype } ] ")" [ "->" type ] ;   (* no "->": returns () *)
ptype      = [ "mut" ] type ;                    (* a function type's parameter: `fn(mut Acc, Int)` *)
typearg    = type | INT ;                       (* INT only as Array's size, which can also be a type parameter *)
sep        = "," | NL ;

block      = "{" { stmt ( NL | ";" ) } [ expr ] "}" ;
stmt       = "let" [ "mut" ] IDENT [ ":" type ] "=" expr
           | "let" tuplepat "=" expr
           | "let" pattern "=" expr [ "else" block ]  (* a pattern that can fail needs the `else` *)
           | "return" [ expr ]
           | "while" cond block
           | "for" ( IDENT | tuplepat ) "in" expr_ns block
           | "break" | "continue"
           | ( "defer" | "errdefer" ) ( block | stmt )   (* not a `let` *)
           | "yield" expr                         (* in a generator, section 6 *)
           | expr [ "=" expr ] ;                 (* a tuple of targets on the left: `(a, b) = e` *)

expr       = unary { BINOP unary | "|>" unary } ; (* precedence: section 5; a line may start with "|>" *)
expr_ns    = expr ;                             (* no struct literal at the top level *)
cond       = cpart { "&&" cpart } ;              (* with no `let`, an expr_ns *)
cpart      = "let" pattern "=" expr_ns | expr_ns ; (* binds tighter than `&&`; no `||` or `|>` beside a `let` *)
unary      = ( "-" | "!" | "~" ) unary | postfix ;
postfix    = primary { "(" [ args ] ")" [ trailing ] | trailing | "[" expr "]" | ( "." | "?." ) IDENT [ "(" [ args ] ")" ] [ trailing ] | ( "." | "?." ) INT | "?" [ STRING ] } ;
trailing   = "{" [ "|" [ cparam { "," cparam } ] "|" ] { stmt ( NL | ";" ) } [ expr ] "}" ;
                                                (* same line; not in expr_ns; bare only after a lowercase name or method *)
args       = arg { sep arg } [ "," ] ;
arg        = [ IDENT ":" ] [ "mut" ] expr ;       (* a named argument; `mut` takes a place *)
primary    = ( INT | FLOAT ) [ IDENT ]             (* a unit right after a number, no space: 5ms *)
           | STRING | "true" | "false"
           | [ IDENT "." ] IDENT [ "{" [ init { sep init } [ "," ] ] "}" ]   (* struct literal *)
           | "(" ")" | "(" expr ")" | "(" expr "," expr { "," expr } ")"   (* tuple *)
           | "[" [ expr { sep expr } [ "," ] ] "]"
           | "{" expr "with" init { sep init } [ "," ] "}"            (* copy with changes *)
           | block
           | "if" cond block [ "else" ( block | if ) ]
           | "match" expr_ns "{" { pattern [ "if" expr ] "=>" expr ( "," | NL ) } "}"
           | "select" "{" { selarm ( "," | NL ) } "}"
           | "|" [ cparam { "," cparam } ] "|" expr | "||" expr
           | "group" IDENT [ "interleaved" ] [ "until" expr ] block   (* until clock.after(ms) or ch.recv() *)
           | "handle" IDENT ":" type "{" { IDENT "(" [ hname { "," hname } [ "," ] ] ")" "=>" expr ( "," | NL ) } "}" "in" expr
           | "stop" expr ;                      (* in an arm of a `handle`; the expression starts on its line *)
hname      = IDENT ;                            (* an operation's parameter, or `_` *)
selarm     = ( IDENT "=" expr | expr | "_" ) [ "if" expr ] "=>" expr ;
                                                (* ch.recv(), ch.send(v) or clock.after(ms) *)
init       = IDENT [ ":" expr ] | ".." expr ;     (* the second only as the last *)
cparam     = IDENT [ ":" type ] | "mut" IDENT ":" type ;   (* a `mut` closure parameter has its type; a union in parentheses *)
pattern    = alt { "|" alt } [ "as" IDENT ] ;  (* an or-pattern, named; not in `let`, `for` or a table test *)
alt        = "_" | IDENT | [ "-" ] INT | STRING | "true" | "false"
           | IDENT [ "." IDENT [ "." IDENT ] ] [ "(" items ")" ]
           | [ IDENT "." ] UPPER "{" [ fpat { sep fpat } [ sep ".." ] [ "," ] | ".." [ "," ] ] "}"   (* a struct *)
           | "(" items ")"                       (* a tuple, or one pattern in parentheses *)
           | "[" [ items ] "]"                  (* a list *)
           | "bytes" "[" [ byteitem { sep byteitem } [ "," ] ] "]" ;   (* a Bytes; at most one ".." *)
byteitem   = pattern [ ":" form ] | ".." [ IDENT ] ;
form       = IDENT | "bytes" "(" size ")"        (* `u8`, `u16_be`, ...; so many bytes *)
           | [ IDENT "." ] UPPER [ "(" IDENT ")" ] ;   (* a `bits` type *)
size       = product { ( "+" | "-" ) product } ;
product    = factor { "*" factor } ;            (* a variable on one side at most *)
factor     = INT | IDENT | "(" size ")" ;
items      = item { sep item } [ "," ] ;        (* at most one ".." *)
item       = pattern | ".." [ IDENT ] ;         (* `..name` only in a list *)
fpat       = IDENT [ ":" pattern ] ;            (* `x` alone is `x: x` *)
tuplepat   = "(" upat "," upat { "," upat } ")" ;   (* unpacking in `let`, `for` and table tests *)
upat       = "_" | IDENT | tuplepat ;
```

## 17. Tools

- **Which compiler.** Every command (`run`, `test`, `check`, `caps`, `derive`, `build`, `fmt`, `lint`, `doc`, `gen`, `new`, `spec`, `explain`, `eval`, `mcp`, the package commands `update`, `remove` and `deps`, the package index commands `search`, `add` and `index entry`, and the language server, `lsp`) runs the compiler written in Limen (`selfhost/limen.lmn`): the `limen` a release installs is that compiler, built from one generated C file with nothing but a C compiler. For one release, a `limen-lsp` installed beside it runs `limen lsp`, for editors set up with that name. Built that way (`-DLIMEN_TOOL`), it reads every argument as its own and holds every file, variable and program, with no operating-system sandbox, as code that ships with Limen. It is built from a C seed (`bootstrap/build.sh`). It checks `run`'s grants before building, builds the development build kept in the cache and becomes it with `Exec.replace`, the grants, `--seed`, `--no-sandbox` and the arguments after `--` passed on; a program that needs a C compiler where there is none it interprets as `eval` does. `test` builds the test binary and runs each test `--run` and `--bench` select in a process of its own, `--coverage` included. The MCP server runs an agent's programs (`limen_run`, `limen_test`) with the `limen` that handed it `mcp`.
- **Running.** `limen run FILE` builds the program as a development build (below) and runs it, with the grants, `--seed`, `--no-sandbox` and `-- ARGS` it was given; the build is kept in the build cache and run where it is, so running an unchanged program again starts at once. `limen test FILE` builds the tests the same way. On Linux (x86-64 and arm64, with glibc) and macOS neither needs a C compiler, except for a program that opens windows. Where one is needed and there is none (`cc`, or the one `CC` names, is not on the PATH), `limen run` says so on stderr and hands the program to `eval` (below), which interprets its IR or refuses what it cannot run; `limen test` stops with an error. `--native` is the default and still accepted. `--interp`, which ran an interpreter until 0.9, is an error now, saying so.
- **Running on every save.** `limen run --watch FILE`, with the other options and arguments `run` takes, builds and runs the program, stays, and does it again each time a file it was built from changes: its sources, its path dependencies', `limen.toml` (whose grants are read again), what an `embed` or `embed_dir` names, or a new file that is now the module a `use` finds. It builds first and only then stops the program that runs, so a mistake is reported while the old program goes on. Stopping is SIGTERM, and SIGKILL when the program still runs 5 seconds later; the new one starts once the old one has ended, so it can listen on the same port, and it starts from nothing: no state is carried over. When the program ends by itself, `--watch` says with what status and waits for the next change. The program has the terminal and stdin. A file saved with the text it had starts nothing. Ctrl-C or SIGTERM stops the program, giving it the same 5 seconds, and ends the watching with status 0. What `--watch` itself says goes to stderr, each line starting `limen: `. It looks at the files' sizes and times ten times a second rather than asking the system for notifications, which mounted directories often do not give.
- `limen build FILE` compiles the program's C with optimisation (`-O3`), for the binary you ship. `limen build --dev`, `limen run` and `limen test` compile it without (`-O0`), which builds faster and runs slower; `limen test --bench` always builds optimised, so benchmarks measure the program you ship. Unoptimised code uses more stack per call, so very deep recursion reaches a task's stack limit sooner.
- **Grants in the program.** `limen build FILE --grant KIND=VALUE` (repeatable) puts the grants in the program, for a tool that is started as any other: `limen build yj.lmn --grant fs=args:ro` makes `yj`, which runs as `yj .name pod.json`. The build prints them, `built in: fs=args:ro`, and `limen caps yj` reads them back.
  - The command line is all the program's: there is no `--`, and `--grant`, `--seed` and `--no-sandbox` are arguments like any other. The sandbox is always on.
  - Only the flags of `limen build` count: what `[grants]` in limen.toml gives is for `limen run`, and a dependency never adds one. `--grant none` builds a program that has its command line to itself and no grants.
  - A directory (`fs=DIR`, `folder=NAME=DIR`) is looked for when the program starts, on the machine it runs on, a relative one from the working directory.
  - Whoever runs it can take grants away, never add one, with the variable `LIMEN_GRANTS`: a list with commas between of what may stay. `LIMEN_GRANTS=none` leaves nothing. A kind stands for all of its grants (`LIMEN_GRANTS=fs,net`); a narrower grant than the program's takes its place (`net=example.com` for `net=*`, and what both permit where neither is the narrower, `net=*.svc:443` for `net=*.svc` and `net=*:443`, `fs=args:ro` for `fs=args`); and a directory keeps the files the command line names to those in it (`LIMEN_GRANTS=fs=/tmp:ro`). A program built without grants does not read it.
  - `--limit` and `--without` (section 9) go in with the grants: `limen build tool.lmn --grant fs=args:ro --limit memory=256MB --without clock`. `limen caps` prints them after the grants, `built in limit memory=256MB`, and with `--json` gives them as `limits`. Whoever runs the program can lower the limits or add one, never raise one, with the variable `LIMEN_LIMIT`: `LIMEN_LIMIT=memory=64MB,time=5s`.
  - It is not for tests, `--emit-c`, WebAssembly or a board. An app for macOS or iOS has its grants another way (below).
  - What is built in is the word of whoever built it. That a program can only do what it was given holds for code you build, or that somebody you trust built.
- `limen build --quick FILE` (experimental, outside the promise of section 20) is a release build made in a fraction of the time: the compiler writes optimised machine code itself instead of handing C to the C compiler. The program does the same and runs somewhat slower than one built without the flag, which stays the way to build the binary you ship. It goes with none of `--dev`, `--tests`, `--emit-c`, `--profile`, `--coverage` and `--target`.
- **Building for another platform.** `limen build --target NAME FILE` makes a program for another system or processor than this machine's, with that platform's `@os` and `@arch` code (section 4, Platforms):

  | NAME | what it makes |
  |---|---|
  | `linux-arm64`, `linux-x86_64` | a static Linux program: one file, with its C library (musl) in it, that runs on any distribution and in an empty (`FROM scratch`) image |
  | `linux-arm64-gnu`, `linux-x86_64-gnu` | a Linux program that uses the machine's glibc, 2.28 or later (Debian 10, RHEL 8) |
  | `macos-arm64` | a macOS program for Apple silicon |
  | `macos-app` | an app for a Mac, `NAME.app` or a disk image with it, on a Mac (Apps for macOS, below) |
  | `ios-simulator` | an app for the iPhone and iPad simulators, on a Mac with Xcode (Apps for iOS, below) |
  | `wasi-wasm32` | a WebAssembly module: a library for JavaScript when the program has `@export` functions, or else a command (WebAssembly, below) |
  | `vm-x86_64` | a program that is its own operating system, for a virtual machine (Virtual machines, below) |
  | `rp2350` | a program for the RP2350, the chip of the Raspberry Pi Pico 2, with no operating system (Microcontrollers, below) |
  | `rp2350-riscv` | the same for the RISC-V processors that chip has besides its Arm ones |
  | `rp2040` | the same for the RP2040, the chip of the first Raspberry Pi Pico |
  | `qemu-m33` | the same for the board QEMU has with that processor, a Cortex-M33, to try and test programs on |
  | `qemu-rv32` | the same for a RISC-V board of QEMU's, with the RP2350's memory |
  | the name of a `[board.NAME]` | a program for that board, described in limen.toml (Microcontrollers, below) |

  A container platform's names mean the same targets: `linux/arm64`, `linux/amd64`, `linux-amd64`. The C is compiled with [Zig](https://ziglang.org)'s C compiler, `zig cc`, which has every target's C library in it, so `zig` on the PATH (`brew install zig`) is all it needs; on a Mac, `macos-arm64` uses the Mac's own `cc`. `LIMEN_TARGET_CC` names another compiler and its flags instead (`LIMEN_TARGET_CC=aarch64-linux-gnu-gcc`). `CC` and `LIMEN_OPENSSL` are for this machine and are not used. The static targets allocate with [mimalloc](https://github.com/microsoft/mimalloc) (MIT license), which the compiler has in it and links in place of the C library's allocator, for the C libraries a program links too; it adds about 120 KB to a program, and its `MIMALLOC_` environment variables work. With `LIMEN_TARGET_CC` a program has the allocator of that compiler's C library. `--dev`, `--profile` and `--emit-c` work with a target; `LIMEN_BACKEND=native` does too.

  A program that may use TLS links OpenSSL, and `limen` gets the target's by itself: the first such build for a target says so and downloads static libraries built for it (4 MB, OpenSSL 3.5) from Limen's releases with `curl`, checks them against the sha256 the compiler has, and keeps them in the build cache, under `fetched/`, also when `LIMEN_CACHE=off`. OpenSSL is then in the program: nothing has to be installed where it runs, and a security fix in OpenSSL reaches it with a newer `limen` and a new build. On a network that does not reach GitHub, `LIMEN_MIRROR` names a place that has the archives under the same names (`https://mirror.example/limen`, `file:///srv/limen`); the sha256 has to be the same.

  A program that uses SQLite (the `sql` module, or `foreign "sqlite3"`) has it inside in the same way: the first such build for a target downloads SQLite's source (3.55.0, from crates.io) and compiles it for the target, which takes about 20 seconds, once. It is thread-safe, and has FTS5, R-Tree and the maths functions, but no loading of extensions.

  The libraries of other `foreign` blocks have to be the target's too, and come from you. `LIMEN_TARGET_LIBS` names a directory with a directory for each target, named as in the table, that has `include` and `lib` in it; a static target needs static libraries built for musl, as Alpine's `-static` packages are. An OpenSSL found there (`include/openssl/ssl.h`) is used instead of the downloaded one, and so is a SQLite (`include/sqlite3.h`, `lib/libsqlite3.a`). With `LIMEN_TARGET_CC` nothing is downloaded: they are in `LIMEN_TARGET_LIBS`, or where that compiler looks.

  `limen deploy` (below) makes an image of a program by itself. With a Dockerfile of your own, for what else the image needs, an image for both processors is a build for each and a `COPY` of the right one, with nothing compiled in the image (`docker buildx build --platform linux/arm64,linux/amd64 .`):

  ```
  limen build --target linux-arm64 app.lmn -o app-arm64
  limen build --target linux-amd64 app.lmn -o app-amd64
  ```

  ```
  FROM scratch
  ARG TARGETARCH
  COPY app-$TARGETARCH /app
  ENTRYPOINT ["/app"]
  ```

  A client that checks servers against the public certificate authorities needs their certificates in the image too, which `scratch` has not: `gcr.io/distroless/static` and `alpine` do. The first build for a target also builds its C library, and takes 20 to 30 seconds.
- **A program in Kubernetes.** `limen deploy [FILE]` (`main.lmn` when it is left out) makes a program's container image and the YAML that runs it, from the program, its grants, and the `[deploy]` tables of limen.toml. There is no Dockerfile to write and no Docker needed: the image is the static program for `linux-amd64` and `linux-arm64`, built as `limen build --target` builds them (so with Zig), alone in one layer. The same source and `limen` give the same image, by its digest. The image sets `MIMALLOC_ALLOW_THP=0`, so that the program does not take memory 2 MB at a time on a node whose Linux gives it out so (transparent huge pages set to `always`): a small API takes about 10 MB less under load there, and is as fast. A program that keeps gigabytes in memory can gain a few percent of speed from huge pages: a patch of the Deployment that sets the variable to 1 allows them again.

  ```
  deploy/kustomization.yaml       yours: written once, for patches and objects of your own
  deploy/base/                    written again each time, to commit
  deploy/chart/                   a Helm chart, after `limen deploy --helm`
  deploy/NAME.oci.tar             the image, for `docker load` or `kind load image-archive`
  ```

  ```toml
  [deploy]
  image = "ghcr.io/you/orders"     # where --push sends it; a tag may follow
  namespace = "shop"               # `default` without it
  ready = "/readyz"                # paths Kubernetes asks; without `ready`, whether the port answers
  live = "/healthz"
  replicas = 2                     # 2 without it, and 1 with a disk
  memory = "128Mi"                 # the limit; these are what it has without the lines
  cpu = "50m"
  storage = "1Gi"                  # the disk for an `fs` grant, which needs this line
  include = ["crd.yaml"]           # files of the project that go along
  platforms = ["linux-amd64"]      # both without it
  network = "cilium"               # or "gke", "eks-auto": below

  [deploy.grants]                  # what it may do there; without the table, [grants]
  listen = "0.0.0.0:8080"
  net = "postgres:5432"
  env = ["DATABASE_URL", "LOG_LEVEL"]

  [deploy.env]
  DATABASE_URL = { secret = "orders" }     # its key DATABASE_URL, or `key = "url"`
  REGION = { config = "cluster", key = "region" }     # of a ConfigMap
  LOG_LEVEL = "info"

  [deploy.files]                   # files in the read-only directory of an `fs` or a `folder` grant
  TLS_KEY = { secret = "orders-tls", key = "tls.key" }

  [deploy.services]                # the pods behind a Service, and their port
  postgres = { pods = { app = "postgres" }, port = 5432 }
  ```

  - **Without a flag** it changes nothing outside the project. `--push` also sends the image to its registry, signed in as Docker's config.json says (`docker login`, credential helpers), and writes the digest into `deploy/base`, so that what runs is that image and no other. `--check` writes nothing, and fails with status 1 when `deploy/base` is not what the program needs now; it needs no Zig, for CI.
  - `--helm` also writes a Helm chart, `deploy/chart`, and from then on each `limen deploy` keeps it up to date and `--check` looks at it too; delete the directory to have none. It has the same objects, as templates. `values.yaml` has what one installation changes: `image`, `replicas`, `resources`, `env`, `secrets` and `configs` (the lines of `[deploy.env]`), `storage`, `service`, `serviceAccount.annotations` (an IAM role on EKS or GKE), `networkPolicy.enabled`, `imagePullSecrets`, `podAnnotations`, `nodeSelector`, `tolerations`, `affinity`, `fullnameOverride` and `crds.enabled` (false for a second release, since Helm lets one release alone have a CustomResourceDefinition). What the program may do is not there: its grants, role and network policy are the program's, and no value widens them. Objects are named after the release (`helm install orders deploy/chart`), but those of a program with `kube.webhooks`, whose Service's name is in its text. Files of `include` are templates as well, with the release's namespace in place of `namespace`'s, and a CustomResourceDefinition stays when the release is uninstalled. The `version` in `Chart.yaml` is yours to raise, and is kept; what `deploy/kustomization.yaml` changes is not in the chart. A file of your own in `deploy/chart/templates` stays as it is. To publish it: `helm package deploy/chart`, then `helm push`.
  - `--apply` runs `kubectl` with the kubeconfig's current context, or `--context NAME`: it prints `kubectl diff`, asks for the context's name to be typed, applies `deploy/`, making the namespace when it is not there, and waits up to 3 minutes for the pods. `--apply --context NAME --yes` does not ask.
  - **The Deployment** starts the program with its grants, as a user that is not root, on a file system that is read-only, with no capabilities. A `listen` grant gives a Service (port 80, or 443 for 443 and 8443; the others keep theirs) and probes. An `fs` grant is a disk mounted at `/` and its path, `fs = "data"` at `/data`. `POD_NAME`, `POD_NAMESPACE`, `POD_IP` and `NODE_NAME` have the pod's own values when the program reads them. `exec`, `foreign` and `ui` have nothing to use in the image, so they are errors: say in `[deploy.grants]` what the program gets there.
  - **Settings.** A program that reads its settings with std `settings` (section 19) says by its struct which variables it needs, so the Deployment has them without a list of them. Each is granted, beside those of `[deploy.grants]`. Its value is the line of `[deploy.env]` or `[deploy.files]` with its name. Without one, a field that is a `secret.Secret` comes from the Secret named after the program, by the variable's name (`optional` when the program can do without it), and one with a default or an `Option` is left out and named in a comment of the YAML. What is left is an error, and so is a value in `[deploy.env]`, or a default, that the field's type does not take, and a secret written there as text: all of them at once, before anything is built, so a pod does not start with settings it would refuse. When the program also reads a file (`settings.file`), a setting without a value is a note, since the file may have it. Only structs of the program's own files are looked at; those of a package are a note.
  - **Files of Secrets and ConfigMaps.** `[deploy.files]` puts keys of Secrets and ConfigMaps in one directory, each as a file by the line's name: `NAME = { secret = "pg" }` or `{ config = "cluster", key = "db" }`, with a name in quotes when it has a dot (`"tls.crt"`). The directory is the one that `[deploy.grants]` gives the program to read, `fs = "/etc/orders:ro"`, or `folder = "settings=/etc/orders:ro"` for a program whose `fs` is its service account (`kube.in_cluster`). Kubernetes writes such a file again when the Secret changes, and a variable only when the pod starts.
  - **The network policy** lets in what the `listen` grants name and out what the `net` grants do. Such a policy knows addresses, pods and ports, but no names. For a host out of the cluster it lets out that port to any address, but for `169.254.169.254`, where clouds keep a machine's credentials, and for a Service every pod of its namespace, unless `[deploy.services]` says which. Each such rule says so, and the program's own grant still refuses the rest. `network` names a network whose policies do know hosts, and writes its kind as well: `cilium` (CiliumNetworkPolicy), `gke` (Dataplane V2, with FQDN network policies on; `*.example.com` is there up to three names deep) or `eks-auto` (EKS Auto Mode).
  - **The role** of a program that uses `kube.in_cluster` comes from its code: the kinds and verbs of the calls that `main` reaches, tests left out, with the lease it takes and what its webhooks need. Commands in pods and connections to them (`k.exec`, `k.forward`) that are for `""`, its own namespace, are in a Role of that namespace; for another, in every namespace. The API server and its service account are granted by themselves. A call whose kind only a run can tell is an error that names the line; `[deploy.rbac]` then has the rules, and adds to the ones found:

    ```toml
    [deploy.rbac]
    rules = [{ groups = ["apps"], resources = ["deployments"], verbs = ["get", "list"] }]     # `names` for some objects only
    ```

    A test on `kube.fake` that is given `role: embed("deploy/base/rbac.yaml")` checks the operator against it.
  - An image with a `net` grant for a host out of the cluster has the certificates this machine trusts in it, at `/etc/ssl/certs/ca-certificates.crt`, for TLS.
- **Microcontrollers.** This is experimental, and outside the promise of section 20. `limen build --target rp2350 blink.lmn` makes a program that is all the chip runs, with nothing but Zig installed: `blink.uf2`, which a Pico 2 takes as a file (hold BOOTSEL while plugging it in, and copy the file to the drive that appears), and `blink.elf`, for a debugger. It says how much flash and RAM the program takes: hello world is about 45 KB of the 4 MB, and 10 KB of the 520. With `--target rp2040` the program is for the first Pico, whose chip has 264 KB of RAM. The RP2350 has two Arm processors and two RISC-V ones, and starts whichever pair the program is for: `--target rp2350-riscv` makes it for the second, which calculate `Float`s in code, not with instructions.

  The language is the same, with reference counting, panics that `catch` stops, and tasks: `group`, channels, `select`, timers and `Shared` run on one thread, one task at a time, and a task goes on until it waits. A program that starts none does not carry their code. What differs:

  - **Root.** `root.stdout`, `stderr`, `stdin`, `clock`, `rand` and `foreign` are there. A use of `root.net`, `fs`, `listen`, `exec`, `env`, `signals` or `ui` is E0169, at the use, since there is nothing on a board for it. No one starts the program with `--grant`, so the `foreign` line of `[grants]` in limen.toml is built in. SQLite and TLS are not there.
  - **Devices.** `root.chip` has the devices of the `chip` the program declares, each a capability (section 4, Devices).
  - **The console.** On a Pico, the first or the second, it is the serial port on GPIO 0 (send, pin 1) and GPIO 1 (receive, pin 2), at 115200 baud, for stdout, stderr and stdin alike.
  - **The clock.** `sleep` and timers are exact to about a millisecond. A Pico has no calendar: `now_ms()` counts from when it started, as if that had been 1970.
  - **The first Pico's processor**, a Cortex-M0+, has no instructions for `Float`s, for a division, or for 64 bits at once: the program has code that does it, and is slower at them. The C library in Zig is not written for it, so the first build puts one that is in the build cache, from Zig's own and a few files of Limen's. The chip has no random number generator either: `root.rand` is made of a bit that follows its ring oscillator, which will do for a game or a delay and not for a key.
  - **Memory.** The heap is the RAM the program's variables leave, less 32 KB for the main stack and 4 KB for interrupts; each other task has a stack of 8 KB, or of 16 on RISC-V, where a panic takes more of it, taken from the heap when it first runs. Running out of heap ends the program with `panic: out of memory`, and a stack that is too deep ends it with `panic: stack overflow`: the RP2350's Arm processors check every push, and the others stop a program that writes to the last few hundred bytes of a stack.
  - **The end.** A panic no one catches prints what it prints everywhere. After it, or when `main` returns, the chip waits to be reset.

  - **Running it here.** `limen run --target qemu-m33 app.lmn -- ARGS` builds a program and runs it in [QEMU](https://www.qemu.org) (`brew install qemu`, `apt install qemu-system-arm`), on a board with the RP2350's processor and memory, or on one with a RISC-V processor with `--target qemu-rv32` (`apt install qemu-system-riscv`, or `qemu-system-misc` where there is no such package): its console is the terminal, and its exit status the command's. `limen test --target qemu-m33`, with a FILE or for the whole project, runs each test that way, so `@os("bare")` code is tested with no board. Tests that take a real `Fs`, `Net` or `Env` are skipped, and said to be; `--bench` and `--fuzz` are refused. The chip's own devices are not there: a test takes them as `virtual` ones (section 4, Devices).

  - **Putting it on the board.** `limen flash --target rp2350 app.lmn` builds a program and puts it on the board that is plugged in, where it starts. A chip with a UF2 bootloader is found by the drive it appears as (a Pico with BOOTSEL held while it is plugged in); `--drive DIR` says where the drive is when it is not under `/Volumes`, `/media` or `/run/media`, or when there are several, and a drive that says it is another chip's is refused. With no drive, a Pico's program goes with [picotool](https://github.com/raspberrypi/picotool), and one for a board with a debug probe with [probe-rs](https://probe.rs), when they are installed.

  - **A board of your own.** For another chip with a Cortex-M0+, M3, M4, M7 or M33, `[board.NAME]` in the program's limen.toml says what it is, and `--target NAME` builds for it:

  ```
  [board.netduino]                 # an STM32F405
  cpu = "cortex-m4"
  clock = 16_000_000
  interrupts = 82
  flash = { at = 0x0800_0000, size = "1 MB" }
  ram = { at = 0x2000_0000, size = "128 KB" }
  console = { send = 0x4001_1004, receive = 0x4001_1004, status = 0x4001_1000, ready = 0x80, received = 0x20 }
  setup = [
      { set = 0x4002_3830, bits = 0x1 },          # GPIOA is on
      { set = 0x4002_3844, bits = 0x10 },         # and USART1
      { set = 0x4002_0000, bits = 0x28_0000 },    # pins A9 and A10 are USART1's
      { set = 0x4002_0024, bits = 0x770 },
      { write = 0x4001_1008, value = 139 },       # 115200 baud
      { write = 0x4001_100c, value = 0x200c },    # on, sends and receives
  ]
  qemu = "netduinoplus2"
  ```

  | Line | Meaning |
  | --- | --- |
  | `cpu` | `"cortex-m0+"`, `"cortex-m3"`, `"cortex-m4"`, `"cortex-m7"` or `"cortex-m33"` |
  | `fpu` | what it calculates `Float`s with, by hand (`"none"`) or for some of the way (`"single"`, `"double"`): `"single"` unless said, `"none"` on a Cortex-M0+ or M3 |
  | `clock` | how often the processor's clock ticks in a second, once `setup` is done |
  | `interrupts` | how many interrupts the chip has, not counting the processor's own 16 |
  | `flash`, `ram` | where they are, and their size in `KB` or `MB` |
  | `stack`, `task-stack`, `handler-stack` | the stacks of `main`, of each other task and of interrupts; unless said, an eighth of the RAM up to `"32 KB"`, a 32nd up to `"8 KB"` and a 64th up to `"4 KB"` |
  | `setup` | what to do to registers before the program starts, in order: `write` a `value`, `set` or `clear` `bits`, or `wait` until `bits` are set, or are `value` |
  | `console` | the serial port that stdout, stderr and stdin are: `send` and `receive` are its registers, and `status` the one whose bits say that a byte can be sent (`ready`, or `busy` for bits that say it cannot) and that one has come (`received`, or `empty`). Or `"debugger"`, for semihosting. Without the line nothing is printed, and stdin is empty |
  | `random` | where random numbers come from, as `{ receive = ..., status = ..., received = ... }`; without it `root.rand` is E0169 |
  | `uf2` | the family ID of the chip's UF2 files, to have one made |
  | `probe` | what [probe-rs](https://probe.rs) calls the chip (`probe-rs chip list`), for `limen flash` with a debug probe |
  | `qemu` | the machine that `qemu-system-arm -M` plays the board as, for `limen run` and `limen test` |

  `cpu`, `clock`, `interrupts`, `flash` and `ram` are needed. An address that is not a multiple of 4 is that of a register of one byte. In QEMU the console is the terminal, and `setup` is left out, since the chip there is ready as it is. A stack that is too deep stops the program on these chips as well, by their memory protection unit, which takes up to 512 bytes of each stack; the few made without one do not notice. A mistake in the table is E0321, and only the program's own limen.toml counts.

  `limen build --target qemu-m33 app.lmn` gives `app.elf` for `qemu-system-arm -M mps2-an505 -nographic -monitor none -serial none -semihosting-config enable=on,target=native -kernel app.elf`: its console is the terminal, its exit status QEMU's, and its memory as large as a Pico 2's. Arguments follow the program's name in `arg=`: `...,target=native,arg="app one two"`.
- **Virtual machines.** `limen build --target vm-x86_64 api.lmn` makes a program that starts with no operating system under it: `api.elf`, one file of about 1 MB, which is the kernel of a virtual machine. It needs Zig, as other targets do. This is experimental, and outside the promise of section 20.

  The program is what `linux-x86_64` makes, `@os("linux")` code and all, with tasks, TCP, UDP, HTTP, TLS and what is made of them (`postgres`, `redis`, `grpc`). What differs:

  - **Running it here.** `limen run --target vm-x86_64 --grant listen=0.0.0.0:8080 api.lmn -- ARGS` builds a program and starts it in [QEMU](https://www.qemu.org) (`brew install qemu`, `apt install qemu-system-x86`), with 512 MB of memory. The terminal is its stdin, stdout and stderr, its exit status is the command's, and each TCP port that a `listen` grant names is that port of `127.0.0.1` here. The program finds this computer at `10.0.2.2`. It does not get this shell's environment.
  - **Starting it elsewhere.** The file is what `qemu-system-x86_64 -M microvm -cpu max -kernel api.elf` takes, and the `kernel_image_path` of [Firecracker](https://firecracker-microvm.github.io) (tried with 1.11). The machine needs a processor with `rdrand`, and may have a `virtio-net` card on the MMIO bus (`-global virtio-mmio.force-legacy=false`). The first serial port is the console. The program ends the machine when it ends, once what it wrote to its connections has arrived, or after 3 seconds.
  - **The kernel command line** (`-append`) has what a program is started with: `NAME=value` is a variable of its environment, and what follows ` -- ` is its command line, so `-append "LOG_LEVEL=info -- --grant listen=0.0.0.0:8080"`. With `limen build --grant` the grants are in the program, and what follows is all its own.
  - **The network.** The machine asks for its address with DHCP, and `main` starts when it has one, or after 5 seconds. `ip=ADDRESS::GATEWAY:MASK::eth0:off:DNS` on the command line gives it one, as Linux takes it, and `ip=off` none. It is IPv4 only, and a UDP datagram holds at most 1,472 bytes.
  - **Root.** `root.fs`, `exec` and `ui` are E0169: there are no files and no other programs. What a program needs of a file is put in it with `embed`; the certificates it trusts too, with `net.trusting`, since there is no list of a system's. `root.signals` is there, and none comes.
  - **Processors.** Tasks run on all the machine's processors at once, up to 64. `limen run` gives it as many as this computer has, and no more than 8; elsewhere it is QEMU's `-smp 4`, or Firecracker's `vcpu_count`. What a program asks of the machine (the network, memory, a wait) is done by one processor at a time.
  - `limen test` does not take it.

- **Apps for macOS.** `limen build --target macos-app todo.lmn` makes an app of a program that uses `ui`: `todo.app`, which the Finder opens and which goes in Applications as any other does. It is built on a Mac with Apple's command line tools, for Apple silicon, and runs on macOS 14 and later. The target and the lines of limen.toml below are under the promise of section 20. How the app is put together inside, and the oldest macOS that a later release's apps run on, are not.

  The `[app]` table of limen.toml says what the app is called, and has these lines, none of which it must have:

  ```
  [app]
  name = "To do"             # in the Finder, the Dock and the menus; the program file's name unless given
  id = "com.example.todo"    # its identifier, which no other app has
  icon = "icon.png"          # a square picture, relative to limen.toml, 1024 pixels wide
  version = "1.2"            # one to three numbers; 1.0 unless given
  ```

  - **A disk image.** With `-o Todo.dmg` the build makes a disk image with the app in it, and the Applications directory to drag it to. The app is called as the image is.
  - **Grants.** Nobody starts an app with `--grant`, so they are in it: the `[grants]` of limen.toml, and those given to the build, `--grant ui=window --grant net=api.example.com`. They are readable in the app's `Contents/Info.plist` (`LimenGrants`), which its signature covers. `ui=window` has to be among them. The operating-system sandbox (section 9) holds the app to them, as it does any program.
  - **Files.** The Finder starts an app in no directory of the user's, so an app has its own: `~/Library/Application Support/` and its `id`. A relative path is in it, and so are the directories of the `fs` and `folder` grants, which are made when the app starts: `fs = "."` is all of it. An absolute directory, or one with `..`, is refused, and so is `fs = "args"`. The user's other files the app has when they pick them in a file dialog (`ui = "files"`).
  - **Other programs.** An `exec` grant works, but an app that the Finder starts has the short `PATH` of the system: `/usr/bin:/bin:/usr/sbin:/sbin`, without Homebrew's programs.
  - **What is in it.** OpenSSL is, the one of `--target macos-arm64`, and SQLite is macOS's own. The build warns of any other library that is not part of macOS, since the app would not start on a Mac without it.
  - **What it prints.** An app that the Finder started has no terminal. `Todo.app/Contents/MacOS/Todo` in one starts it with what it prints, a panic too, in sight.
  - **Another Mac.** Without `--sign`, the app has no one's signature. It opens on the Mac that built it. On another, where it was downloaded or sent, macOS refuses it at first, and its user has to allow it in System Settings, Privacy & Security, with Open Anyway.
  - **A signature.** With an account in Apple's Developer Program and its Developer ID certificate in the keychain, `--sign "Developer ID Application: NAME (TEAM)"` signs the app, and the disk image, as Apple asks for: with the hardened runtime and the time. Then Apple has to notarize it, and the image keeps its answer:

  ```
  limen build --target macos-app todo.lmn -o Todo.dmg --sign "Developer ID Application: NAME (TEAM)"
  xcrun notarytool store-credentials limen            # once: the account, and a password for it
  xcrun notarytool submit Todo.dmg --keychain-profile limen --wait
  xcrun stapler staple Todo.dmg
  ```

  Any Mac then opens it. The Mac App Store takes no such app: it asks for its own sandbox, in which a program cannot start Limen's.
- **Apps for iOS.** `limen build --target ios-simulator todo.lmn` makes `todo.app`, an app for the iPhone and iPad simulators, on a Mac with Xcode, whose compiler and SDK it takes. It runs on iOS 17 and later. This is **experimental**, as `ui` on iOS is: it is outside the promise of section 20 and may change in any release. A phone itself is not a target yet.

  The program is one that uses `ui`, with a `main` as everywhere; UIKit draws it. The `[app]` table of limen.toml says what the app is called, and has these lines, none of which it must have:

  ```
  [app]
  name = "To do"             # under its icon; the name of the .app file unless given
  id = "com.example.todo"    # its identifier, which no other app has
  icon = "icon.png"          # a square picture, relative to limen.toml, 1024 pixels wide
  version = "1.2"            # one to three numbers; 1.0 unless given
  ```

  - **Grants.** Nobody starts an app with `--grant`, so they are in it: the `[grants]` of limen.toml, and those given to the build, `limen build --target ios-simulator todo.lmn --grant ui=window --grant fs=.`. They are readable in the app's `Info.plist` (`LimenGrants`), which its signature covers. `ui=window` has to be among them.
  - **Files.** An app on iOS has a directory of its own and no other. A relative path is in its `Documents`, and so are the directories of the `fs` and `folder` grants, which are made when the app starts: `fs = "."` is all of `Documents`. An absolute directory, or one with `..`, is refused.
  - **The sandbox.** iOS shuts in every app itself and takes no profile from it, so Limen's own (section 9) is not there. The capability checks are.
  - **What is not there.** An `exec` grant is refused, since an app cannot start programs.
  - **TLS.** `https://` and the rest of TLS work as elsewhere, with the OpenSSL that the first build downloads. Whom to trust the app asks iOS (Security.framework), so what the user or a company's profile adds counts too. `net.trusting(ca)` still trusts its own certificates only.
  - **Tests** (`--tests`) build a program and not an app, for `xcrun simctl spawn booted`.
- **WebAssembly.** `limen build --target wasi-wasm32 FILE` compiles the program with Zig to a `.wasm` file for WASI (preview 1). A program that waits (it uses `group`, channels, timers, `Shared`, `select`, or in a library `Net` or a function from JavaScript) also needs Binaryen's `wasm-opt` on the PATH (`brew install binaryen`, `npm install -g binaryen`), which makes a function able to stop and go on. `LIMEN_TARGET_CC` names another clang with a WASI C library, `"/opt/wasi-sdk/bin/clang --target=wasm32-wasip1"`.

  With no `@export` function the program is a command: it has its `main`, and a WASI host that has WebAssembly's exceptions runs it with the grants after its name, `wasmtime -W exceptions=y --dir . app.wasm --grant fs=. -- ARGS`.

  With one or more, it is a library: `main` is left out, and beside `app.wasm` the build writes `app.js`, an ES module that loads it in a browser, Node or a bundler with nothing installed, and `app.d.ts`, its TypeScript types. With the Vite plugin in `npm/` (`limen-lang/vite`) a page imports the `.lmn` file itself, and it is built again when it changes.

  ```
  // An item for sale.
  struct Item { name: Str, price: Float, tags: List[Str] }

  @export
  fn total(items: List[Item], code: Str = "") -> Result[Float, Str] { ... }

  @export
  fn countdown(clock: Clock, out: Stdout, from: Int) { ... }
  ```

  ```ts
  import { load } from "./app.js";

  const app = await load();
  const r = app.total([{ name: "tea", price: 4.5, tags: [] }]);
  if (r.ok) console.log(r.value); else console.log(r.error);
  await app.countdown(app.root.clock, app.root.stdout, 3);
  ```

  A function keeps its name, without its module (two the same are E0334), and its doc comment. Values are copied on the way in and out, and checked on the way in: a wrong one is a `TypeError` or `RangeError` that says where (`total: items[0].price should be a number, not "4"`).

  | Limen | TypeScript |
  |---|---|
  | `Int`, `Int8` to `Int32`, `UInt8` to `UInt32` | `number`, an integer of that range. An `Int` past 2^53, which a number does not hold exactly, is a `RangeError` either way: return it as a `Str` or a `UInt64` |
  | `UInt64` | `bigint` |
  | `Float`, `Float32` | `number` |
  | `Bool`, `Str`, `Bytes`, `()` | `boolean`, `string`, `Uint8Array`, `undefined` |
  | `List[T]`, `Array[T, N]` | `T[]` |
  | `Map[K, V]` | `Map<K, V>`; `K` is `Str`, `Bool` or an integer |
  | `(A, B)` | `[A, B]` |
  | `Option[T]` | `T \| null`; not an `Option` of an `Option` |
  | `Result[T, E]` | `{ ok: true, value: T } \| { ok: false, error: E }` |
  | a struct | an interface with its fields, by their `@key` or name. Code in the function's file must be able to name every field |
  | an enum whose variants hold nothing | its variants' names, `"Red" \| "Green"` |
  | another enum | `{ tag: "Circle", value: number } \| { tag: "Empty" }`; `value` is a tuple for a variant with several |
  | a refined type, or a distinct type with a `where` | its base, and only as a result: take the base and make one with `from` |
  | a distinct type | its base |
  | a `bits` type | does not cross: take and give its integer, with `from_bits` and `to_bits` |
  | `dyn Error` | its message, a `string`, and only as a result |
  | `fn(A, B) -> R` | `(a: A, b: B) => R`, and only as a parameter of its own (below) |

  Anything else (a channel, a type or `mut` parameter) is E0334. So is a capability other than `Stdout`, `Stderr`, `Clock`, `Rand`, `Net` and `Fs`, which a function takes as a parameter of its own and JavaScript passes from `app.root`. `load(source, { stdout, stderr })` takes functions that get each line printed, the console's without them. A parameter with a literal default may be left out.

  A function that takes a capability returns a promise, and its tasks run beside the page's own work and other calls. One that takes none runs to its end at once. A panic is a `LimenPanic`, thrown or the promise's, with the message and `where` in the source; the program goes on. One that runs out of stack or memory stops the program for good: calls after it throw, and `load` makes a new one.

  **Functions from JavaScript.** A parameter `each: fn(Item) -> Bool` takes a JavaScript function, which the program calls as any other. JavaScript runs it while the program is not running, so it may call the program's functions; other tasks go on meanwhile. When the exported function takes a capability, what it is passed may return a promise (`(a: Item) => boolean | Promise<boolean>`), and the task that called it waits for it. A function that takes none has nothing to wait with, and a promise there is an error. What the function returns is checked as an argument is. One that throws, or whose promise is refused, is a panic in the task that called it, with the error's message: `catch` takes it, and otherwise the caller gets a `LimenPanic` whose `cause` is what was thrown. The function is let go when the call it was passed to is over.

  **HTTP in a library.** A function that takes `Net` makes requests with `http` (`get`, `request`, `request_fold`, `request_lines` and what is built on them) or `net.get`, as it would natively, and they go through the page's `fetch`: a body arrives piece by piece, a deadline or a closed connection aborts the request, and several run side by side. `app.root.net` is any host, and `net.only` narrows it as always. What `fetch` decides is the browser's: the certificates (so `trusting` and `presenting` are errors) and the protocol, which hosts let the page read their answers (CORS; a refusal is `Failed("net: Failed to fetch")`, with the reason in the browser's console), and some headers a page cannot set. A request sends no cookies, reads no cache and follows no redirect: Node gives the 3xx response, a browser an error, since it does not say where to. `load(source, { fetch: (url, init) => fetch(url, { ...init, credentials: "include" }) })` puts another function in its place. A `Conn` there carries that one HTTP/1.1 request and its response, so other protocols (`postgres`, `redis`, HTTP/2) are `Failed`.

  **WebSockets in a library.** `websocket.connect` opens the page's own `WebSocket`, and `send`, `fold_messages` and `close` work as they do natively. What a page cannot do with one stays so: it sends no headers of its own, is not told why a connection was refused, answers pings by itself and sends none (`ping` does nothing), and closes with 1000 or 3000 to 4999 (another code goes as none). A task that sends faster than the network takes waits while more than 4 MB are held. `load(source, { webSocket: (url, protocols) => ... })` makes them instead, which a Node older than 22 needs.

  **Files a page keeps.** `app.root.fs` is a directory of the program's own, which the browser keeps between visits, in IndexedDB. `sql.open(fs, "notes.db")` is a database there, and `fs.read`, `fs.write` and the rest work on files.

  ```
  @export
  fn add(fs: Fs, text: Str) -> Result[(), Str] { ... }     // sql.open(fs, "notes.db")
  ```

  ```ts
  await app.add(app.root.fs, "milk");   // kept, once this is settled
  ```

  - A call's promise is settled once what the call wrote is kept, and is refused when it could not be (no room, say). A page closed at any moment leaves what the program had written until some moment before, all of it, as a machine that loses power does; a transaction it was in the middle of is rolled back at the next visit.
  - The files are the origin's, under the .wasm file's name; `load(source, { files: "NAME" })` gives another name. A call that takes `root.fs` has them to itself among the pages open on them, so the calls of a second tab wait until those of the first are over, and then see what they wrote: a function that never returns should not take it. Within a page calls run side by side, and one that waits in the middle of a transaction makes the others' statements fail with `database is locked`. (The browser's locks need HTTPS or localhost. Elsewhere a call is refused when another page wrote in between.)
  - They are in memory while the page is open, so they are for tens of megabytes; for more, see `disk` below. A browser short of space may delete what a site keeps unless the page asked it not to (`navigator.storage.persist()`). In Node, which has no IndexedDB, they last as long as the program.

  **Files larger than memory.** `load(source, { disk: true })` keeps the files in the origin's private file system instead and leaves them there: the program reads and writes the pieces it needs, so a database may be as large as the browser's quota for the site. Browsers let only a dedicated worker do that, on HTTPS or localhost, and `load` anywhere else (the page itself, Node) is refused. The page talks to its worker with messages:

  ```ts
  // worker.ts
  import { load } from "./app.js";
  const loading = load(undefined, { disk: true });   // not awaited here: a message that comes meanwhile would be lost
  onmessage = async ({ data }) => {
    const app = await loading;
    postMessage(await app.add(app.root.fs, data));
  };

  // page.ts
  const worker = new Worker(new URL("worker.ts", import.meta.url), { type: "module" });
  worker.postMessage("milk");
  ```

  What is said above holds, but for this:

  - The first call that takes `root.fs` brings along the files IndexedDB kept under the same name, if any. They stay in IndexedDB too, as they were: neither side sees what is written to the other from then on.
  - What a call wrote is on the disk as the program goes, not at one moment. A page closed or a machine that loses power in the middle of a call leaves a SQLite database as it was before the transaction, and a file of `fs.write` may be cut short.
  - Each file and directory is one the browser holds open while a page uses them, so they are for some large files, not for many thousands of small ones. The names in the private file system are numbers: other code there cannot open `notes.db`.
  - SQLite sorts what does not fit its cache in temporary files there too, so an index over a large table needs room on the disk and not in memory. The rows of `db.query` are in memory, as ever: ask for some at a time.

  **SQLite.** `sql` works in commands and libraries. The first build that uses it downloads SQLite's source, pinned by its sha256, compiles it with Zig (about 20 seconds) and keeps it in the build cache; `LIMEN_MIRROR` names another place to get it from, and `LIMEN_TARGET_LIBS` a directory with `wasi-wasm32/include/sqlite3.h` and `wasi-wasm32/lib/libsqlite3.a` of your own. It adds about 1.3 MB to the .wasm file (0.5 MB compressed). A library opens a database with the `Fs` JavaScript passes (above) or in memory, `sql.memory()`; a command opens files under its `Fs`. WASI has no file locks or shared memory: there is no WAL, and two processes must not write one database. A statement stops the program's other tasks while it runs, and still ends at its task's deadline.

  A WebAssembly program has one thread: tasks take turns, giving way where they wait. It has no other C libraries, so a program that calls `foreign` functions is refused; no sockets or processes, so `Listen` and `Exec` calls, and a command's `Net` calls, return `Denied` or `Failed`; no OpenSSL, for what `crypto` takes from it; and `stop_requested()` and `signals` never send. A task's stack is 256 KB (`LIMEN_STACK_KB` changes it for a command) and an exported call's at least 1 MB.
- **Debugging.** A development build has debug information for its Limen code. Its C marks every Limen statement with `#line N "file.lmn"`, on every C line the statement becomes, and is compiled with `-g`, so lldb, gdb, the sanitizers and crash traces show Limen files and lines: `breakpoint set --file app.lmn --line 15` stops there, and a crash in C called from Limen shows the chain of Limen calls that led to it (`bt` in lldb: `wf_deep(...) at app.lmn:7`). The code the compiler adds between functions shows as `<generated>`. On macOS the debug information is collected next to the binary (`app.dSYM`, by `dsymutil`), and such a build is not taken from or put in the build cache, whose binaries' debug maps would name object files that are gone. A variable's C name is its Limen name, two underscores and a number (`total__15`), in every build, so a debugger shows `total__15 = 42` rather than an anonymous slot; the compiler's own temporaries show as `t__12` and the like. `limen build --emit-c --dev` writes the marked C; an optimised build's C has no marks. In the machine code the compiler writes itself (Development builds, below) a variable keeps its Limen name alone (`total`, or `total_2` for a second one of that name in the function), and the compiler's temporaries are left out. `editors/vscode/debug/limen_lldb.py` has lldb show values as Limen writes them (`command script import` it): `[1, 2]`, `Some(4)`, `{"a": 1}`. The VS Code extension, whose debugger is lldb-dap, uses it too.
- **Profiling.** `limen build --profile` (and `limen run --profile`) builds a program that reports where its CPU time went when it exits, to stderr: for each function, its own CPU time (not counting the functions it calls), its share, and how many times it was called, the busiest first. Every function counts its calls and marks itself as running; a timer samples the running function about every millisecond of CPU, and the CPU the process used (from `getrusage`) is shared out by the samples. A task that waits counts nothing while it waits, and a task switch keeps each task's function apart. Counting calls costs time: a function called millions of times runs slower than unprofiled (fib(36), 48 million calls: 0.42 s against 0.30 s). Time in the runtime and in C outside any Limen function shows as `(runtime and C)`. To look at a program while it runs, a server in production say, use the std module `inspect` instead (section 19): it counts no calls, and any release build will do.
- **Coverage.** `limen test --coverage FILE` runs the tests native, in a development build whose statements record that they ran, and then says which lines of the program's own functions (not its tests, not the standard library, not the conversions the compiler writes) they ran: a line counts when a statement or a block's value the program wrote starts on it. It prints the share per file and the lines that did not run, as ranges (`not run: 51-53, 88`); with `--json` the result has a `coverage` list of files with `lines`, `ran` and `missed`. It cannot be combined with `--bench`. The test binary lists the places that ran on stderr at exit (a panicking test's too), one `limen-coverage: OFFSET FILE` line each, and `limen test` takes them out of what it reports; a test that crashes without exiting (a stack overflow) counts nothing. `limen build --coverage FILE --emit-c` gives the same C.
- **The language server** publishes a file's diagnostics as soon as the program checks, and builds the index for go-to-definition, references, rename and highlighting only when one of those is asked for. Of edits that arrive faster than a large program checks, only the newest of each file is checked.
- **Lints in the language server.** The language server lints with the linter `limen lint` runs, in its own process, and publishes the warnings L0001 to L0005 it finds in the file together with the checker's diagnostics, each lint's fix offered as a quick fix like the checker's. What is linted is what is saved, so a file is linted when it is opened, when it is saved (with the other open files whose program uses it), and when an edit brings the text back to what is saved. An edit withdraws the file's lints, whose places would no longer be right, until the next save; the text the editor alone holds is never linted. The checker's diagnostics always come first: they are published as soon as the program checks, and lints are found afterwards, only while the server has no message waiting, one file at a time (a file whose lint has begun is finished before the next message is read). A program that does not check is not linted, in any of its files, and neither is a file of the standard library or one of a dependency in the cache. Since a program is linted only after it checked, every git dependency it uses is already in the cache, and linting fetches nothing.
- How a program that builds as one is put together (below: which do not): the runtime is compiled once, as an object kept in the build cache, and its declarations once, as a precompiled header where the C compiler is clang. The program's C is cut into pieces that compile at the same time (one per core, or `LIMEN_JOBS` at once) against a shared header, then linked with the runtime; a program of up to 3,000 lines of functions is one piece, compiled and linked in one step. A piece holds the functions of a few modules, and where it ends depends on the names of the functions around it, so a change to one function changes the text of its piece only; each piece's object is kept in the build cache by its text, so the other pieces are not compiled again. Generated names (a function's temporaries, closures, string literals, generic instances) are numbered within their function or named from what they are, never counted across the program, for the same reason. Measured on an Apple silicon Mac with the runtime already cached: hello world builds in 0.05 s, a 400-line HTTP and SQLite service in 0.65 s optimised and 0.2 s with `--dev`, and the self-hosted compiler (420,000 lines of C) in about 11 s. The first build with a new C compiler or flags compiles the runtime too, which takes about 0.8 s. The finished binary is cached by the exact C text and command line, and found again before any C is generated by what the program was built from: its source files, embedded files, the compiler, the flags and the environment variables that decide the build. So building an unchanged program again costs only loading its files, a few hundredths of a second (the compiler itself, 44,000 lines, in 0.2 s). With `LIMEN_CACHE=off`, a one-piece program is compiled as one file, which leaves out the parts of the runtime it doesn't use. `limen build --emit-c` writes that one file, which needs nothing but a C compiler.
- A development build (`limen build --dev`, `limen run`, `limen test`) is made of units instead: each module of the program is lowered on its own and made one object, which the build cache keeps by the module's source, the declarations of other modules that its names lead to (a type, what its fields are of, its methods; never the body of a function without type parameters), the compiler and its flags. An edit to the bodies of one module's functions compiles that module alone, one to a declaration (a function's, a type, a method, a generic function) also the modules whose names lead to it, and the other modules' objects come from the cache: a one-line edit to a 200-module, 73,000-line program rebuilds in 0.1 to 0.3 s on a 4-core Linux VM, and a clean build of it takes 1.3 s. After such an edit the compiler loads and checks only the modules it makes again and those they use, and when nothing changed and the program is still there, it is left as it is. On Linux (x86-64 and arm64) and macOS (arm64) the compiler writes a unit's machine code itself, unoptimised. The operations that are C functions of the runtime's or the standard library's come compiled inside `limen`. The runtime comes compiled inside `limen`, for the machine it runs on, and the first build with a new `limen` puts it in the cache, once more for programs that use TLS; the C compiler makes the runtime for a program that uses the std `inspect` module, where `limen` was built without it (without OpenSSL 3, for TLS), where a program that uses TLS is not linked by the compiler (below) or `LIMEN_OPENSSL` is set, where `CC` names something other than `cc`, `gcc` or `clang`, and where `MACOSX_DEPLOYMENT_TARGET` is set. That C is kept apart from the program: a library operation is named by its text and by the definitions of the types in it, and a standard library function the C compiler makes has an object of its own, so another program that uses them finds them in the cache, and a program that uses only what others have used runs no C compiler, except to link where the compiler does not (below). The compiler links the program itself, on Linux against the machine's glibc (and libm and libgcc_s, where the program uses something of theirs), and its OpenSSL 3, SQLite and the shared libraries of foreign blocks where the program uses them, into an ordinary position-independent executable with its symbols, unwind tables and debug information. On macOS it does the same against the system's libraries, SQLite among them, and Homebrew's OpenSSL 3 and foreign blocks' libraries where the program uses them, and signs the program for the machine alone (an ad-hoc signature); the debug information stays in the build cache's objects, which the program names, and `limen build --dev` collects it beside the program where the developer tools are installed. A foreign block's library is looked for in `LIBRARY_PATH`'s directories, then where the machine keeps its own (`/usr/local/lib` on macOS, and some of the system's by name). The C compiler links instead for a program whose library is static or found nowhere there, on a machine whose C library is another (musl), where `MACOSX_DEPLOYMENT_TARGET` is set, and wherever the compiler's linker meets something it does not know; `LIMEN_LINK=cc` has it link always, and `LIMEN_LINK=limen` makes what the compiler can't link an error. `LIMEN_BACKEND=c` has the C compiler make all of it, as a build does where `CC` names something other than `cc`, `gcc` or `clang` (a wrapper that adds a sanitizer sees all of the program) and one for `--target`, where `LIMEN_BACKEND=native` asks for the compiler's own. A unit calls the other units' functions by their C names. A module of the standard library or of a dependency has only the functions the program calls and what they reach. Every generic instance and prelude function the units use is in a shared part, kept the same way, which a unit calls by name; it is divided by the modules whose types and functions an instance is of, so that an edit to one of them makes only its own again (with `LIMEN_BACKEND=c` it is one, split into pieces). What one function learns of another (that it is pure, that it only borrows a parameter) stops at the unit's edge, so a development build may copy and free a little more than a release build. `LIMEN_UNITS=0` builds as one program, and so do `--profile` and `--coverage`.
- A release build (`limen build`) is made of units too, each compiled by the C compiler at `-O3`, and gives up nothing that building the whole program at once knows. Each unit writes down what its functions say of themselves (which functions they call, which parameters they only borrow, what would make them impure, whether they cancel a task), and what all the units' lines come to is part of what each unit's C is made from and of its key in the cache. So when an edit changes what another module may rely on, that module is compiled again, and otherwise only the edited one is. There is no shared part: a unit has its own copy of each generic instance and prelude function it uses and of each short function (a body of 160 bytes or less) of another module it calls, so the C compiler inlines them, and is compiled again when one of them changes; the conversions the compiler writes for a type (what `json.to_value` and `json.from_value` do for it) are in `json`'s own unit, however many modules use them; a function no other unit calls is `static`. As in a development build, after an edit to the bodies of functions the compiler loads and checks only the edited modules and those they use (`LIMEN_KEEP_CHECKED=units` has it look at all of them). A one-line edit to the 200-module program above rebuilds in about 0.45 s (3.8 s as one program), most of it the C compiler's time on the edited module, and a clean build takes as long as it did. On Linux a release build made of units uses clang when it is installed and `CC` is not set, since it makes a large program in about three quarters of gcc's time and most programs run as fast; `CC=gcc` or `CC=cc` keeps the other, and a build clang cannot make goes to `cc`. With gcc the runtime's object is made in parts, on every core (`-flto`, and joined again), so where `limen` does not bring it compiled (above) the first build with a new compiler or flags takes about 2 s for a small program instead of 4.5 s. Programs for `--target` WebAssembly, `limen test`'s release builds, fuzzing, `--emit-c`, `--profile`, `--coverage`, `LIMEN_UNITS=0` and `LIMEN_CACHE=off` build as one program.
- A quick release build (`limen build --quick`, experimental) is made of the same units, with what each says of its functions, but the compiler writes their machine code. It puts small functions where they are called, keeps values in registers, drops repeated loads, checks and paired retains and releases, and moves what does not change out of loops. As in a development build, the runtime comes compiled inside `limen`, the compiler links the program itself where it does so for a development build, and an operation on a `Simd` value is a call of a function of the runtime's, but for arithmetic, `eq` on lanes of one byte and loads from a list or `Bytes`, which `--quick` writes as vector instructions for values of 16 bytes or more. A function with `defer`, `select`, a group's deadline or a `@const` value is written as a development build writes it. On a 4-core Linux VM with the runtime cached, a clean build of a 73,000-line program takes about 1.7 s, where the C compiler takes over 20 s; six small compute-heavy programs run in 1.3 times the time of their default builds on average, the worst (a recursive Fibonacci) in twice. Where `CC` names something other than `cc`, `gcc` or `clang`, `--quick` builds as without it.
- **The front-end stamp.** The compiler remembers what a command said of a program, so that a command on a program nothing has changed in does not parse or check it again: `limen check` prints the diagnostics it printed and ends with the status it ended with, and `limen build`, `limen run` and `limen test` go to the binary in the build cache without generating the C that names it. What is remembered is a file in the build cache, `front/KEY` beside `git/` and the binaries, kept and trimmed as they are (the newest 200 stay). KEY is a digest of which build of the compiler this is, the directory it may read and the working directory, the command and its flags, the main file as it was named, and the environment a result depends on: `LIMEN_CACHE`, `XDG_CACHE_HOME` and `HOME`, and for a build `CC`, `LIMEN_OPENSSL` and the variables the binary's own key includes. The file lists every input with a digest of what it was: each source file read (the program's, its modules', a path dependency's, file by file), `limen.toml` and `limen.lock`, each dependency's `limen.toml`, each file an `embed` names and every file with its name under an `embed_dir`, the hash `limen.lock` records for each git dependency, and each place a module was looked for and not found, so a `json.lmn` created beside a program that used the standard library's `json` is seen. Before a stamp is used every one of them is read and compared again; one difference, a stamp that cannot be read, a stamp another build of the compiler wrote, or a binary that is no longer in the cache, and the command runs in full and writes the stamp anew. The standard library is not listed, since it is part of the compiler, whose build is in the key: the compiler knows its build by a digest of its own sources. A stamp is never an error: one that cannot be read or written is not used. With `LIMEN_STAMP=off` in the environment every command runs in full, and so it does with `LIMEN_CACHE=off`, which leaves no cache to keep stamps in. The commands with a stamp are `check FILE` (with `--json` too), `build` (with `--tests` and `--profile`), `run`, and `test --bench`; `check` and `test` with no FILE, `test` without `--bench`, `build --dev`, `build --emit-c`, `--coverage`, `caps`, `derive`, `eval`, `lint`, `fmt` and `doc` always run in full (`test` has a record of its own, of the tests that passed: section 12).
- **Phase times.** With `LIMEN_PHASES=1` in the environment the compiler says on stderr how long each phase of a command took, one line each, `limen: phase NAME N ms`: `manifest` (limen.toml and the dependencies), `parse` (reading and parsing every file, with their count), `rename` (the modules made one program), `check: declarations`, `check: bodies` and `check: summary` (the type checker), `derive` (writing the conversions `@derive`, `json.encode` and the like ask for) and then `recheck: declarations`, `recheck: bodies` and `recheck: summary` (the program checked again with them in it), `caps`, `lower`, `passes` and `cgen` (the IR, the passes over it, the C), `cc` (the C compiler, or the build cache) and `stamp` (reading or writing the front-end stamp, with `hit`, `miss`, `stale`, `unreadable` or `off`). Without the variable nothing is printed and nothing is measured.
- **`eval`, for the playground.** The compiler (`selfhost/limen.lmn`) has a command for the playground: `limen eval FILE [-- ARGS...]` checks the program as `check` does (errors end it with status 1) and then runs it by interpreting its IR after the passes C generation runs, so it runs where there is no C compiler, as in the playground beside the book, where the compiler is built to WebAssembly. It runs a program with exactly the native build's output, panics (message and place) and exit status, or refuses it before it starts: a program that uses tasks, groups, channels, `select`, calls into C, or the Net, Fs, Listen, Env, Exec or Foreign capability gets `limen eval: FILE:LINE:COL: not available in the playground: WHAT` (WHAT is `tasks`, `channels`, `select`, `calls into C` or `the Fs capability` and so on, LINE and COL where the first such use's statement starts) on stderr and status 2. Stdout, Stderr, Stdin, Clock, Rand and `root.args()` work as natively, `--seed N` included. Its stack is the playground's, not main's 1 GB: past 1,200 nested calls it stops with `limen eval: the program ran out of stack in the playground (more than 1200 nested calls)` and status 1, which neither `catch` nor `defer` sees, as natively neither sees a stack overflow.
- **`repl`, code as you type it.** `limen repl [--grant KIND=VALUE]... [-- ARGS...]` reads entries from standard input and runs each as it comes. An entry is an expression, one or more statements, or one or more declarations (`fn`, `struct`, `enum`, `interface`, `type`, `use`), and goes on on the next line while a bracket is open or where it cannot end yet, as after `1 +`; there an empty line ends it. `root` is in scope, and `use NAME` takes a module of the working directory, a dependency or a standard one, as in a file there.
  - **What an entry leaves.** The variables it declares, printed as `x: Int = 5`; a last expression with a value is printed the same way and is the variable `it`. Functions, capabilities, iterators and shared cells are printed as their type alone, and a value longer than 4,000 bytes is cut. A value is written as string interpolation writes it, with characters that are not ASCII as themselves. A variable whose type is not all known, as in `let xs = []`, is not kept. Nothing is run twice: an entry gets the values the ones before it left.
  - **Declaring again.** A `let` or a declaration replaces the one of the same name. A closure keeps the values and functions it was made with; a function calls the current ones, so a declaration that the others no longer check with is refused. Declaring a type again forgets the variables of the type it replaces.
  - **Errors.** An entry that does not check, panics, or returns an error (`?` on an `Err`) prints what was wrong, with its place as `repl[N]:LINE:COL` (the Nth entry), and leaves the variables as they were; what it wrote to a file stays written. When standard input is not a terminal there is no banner or prompt, and the exit status is 1 if an entry failed.
  - **Commands.** `:type EXPR` prints an expression's type and does not run it, `:vars` lists the variables, `:reset` forgets everything, `:help` and `:quit`. At a terminal there are the usual keys: the arrows, a history of the session, Home, End and Ctrl with A, E, K, U, W and L. Ctrl-C drops what is being typed and Ctrl-D leaves. While an entry runs, Ctrl-C ends the REPL.
  - **What it can do.** Entries are interpreted, as by `limen eval`, but can go 20,000 calls deep. Files, the environment, programs and outgoing connections need a grant, on the command line or in `limen.toml`'s `[grants]`, as for `limen run`. The grants are kept by the interpreter and not by the operating-system sandbox, and a program run through `Exec` sees the whole environment `limen` was started with. Tasks, channels, `select`, calls into C, TLS (`https://`, `connect_tls`) and `Listen` are not there: an entry that reaches one stops with `panic: the REPL does not have tasks` and so on, and only then.
- `limen fmt FILE` prints the canonical formatting (`--write` rewrites, `--check` verifies).
- **`lint`.** `limen lint FILE... [--fix] [--all] [--json]` checks each program as `check` does and then reports what the type checker does not ask for, as warnings with codes of their own (section 15): a variable never used, a closure's only parameter included, but not those of a closure with several, whose caller says how many it has (L0001), a `Result` never used (L0002), a capability parameter never used (L0003), a `match` that `?` would say (L0004), a name that shadows another without being made from it (L0005), a `match` that `if let` or `let ... else` would say (L0006), and a call whose arguments make one of the function's `requires` false (L0007: only Int literals and the lengths of list and string literals written at the call are read, so `pick([1, 2, 3], 5)` against `requires i < xs.len()` is reported and `pick(xs, 5)` is not). It reports the program's own files, the modules beside it included, and not the standard library's or a dependency's; `--all` reports those too. A name that starts with `_` is never reported, and `let _ = value` is how a `Result` is ignored on purpose: that is how a place says it means it, and there is no attribute for it. The warnings go to stderr with their count and the status is 1; with nothing to report it prints `ok`, status 0. The checker's own warnings are printed and counted with them. A program that does not check is not linted: its errors are printed as `check` prints them, status 1, and the command stops there. `--json` writes the diagnostics on stdout as `check --json` does, each with its fix when it has one. A module two of the programs share is reported once. `--fix` applies the fixes to the files and reports what is left (`fixed N in FILE` on stdout, or `"fixed": N` in the JSON); it cannot be combined with `--all`. L0001, L0002, L0004 and L0006 have fixes (`_x`, `let _ = `, `value?`, `if let` or `let ... else`, left as a note when the rewrite would lose a comment); L0003 and L0005 do not, since removing a parameter changes its callers and a new name is the author's to choose. Fixes that overlap, such as a `match` inside a `match` that are both rewritten, are applied a round at a time, each round to the program as the last one left it. After each round the program is checked again; when it no longer checks, the files are put back and the round is tried again in halves, down to the fixes that do not check, which are left out, so `--fix` never leaves a file that fails to check. The fixed program is checked as the program it was linted in: a module another program also uses is not checked against that one. The MCP server reports lints as `limen_lint`, and the language server by running this command (below).
- `limen lsp` is a language server (diagnostics, hover, definition, references, rename, completion, parameter hints, quick fixes, outline); `limen mcp` is an MCP server exposing check, run, test, format, lint, caps, type-at, references, rename and the spec to coding agents. Rename is refused when it is unsafe: the renamed program must check with no new errors, and the new name must refer to exactly the renamed places.
- **What an agent's programs may do.** `limen mcp` runs programs that nobody has read. They get no grants, and these limits (section 9): `memory=512MB`, `tasks=10000`, `output=1MB`, `disk=100MB`, and the call's `timeout_seconds` (10, at most 60) for the build and the run together. Whoever starts the server can allow more: `limen mcp --grant fs=./reports:ro --grant net=api.example.com:443 --limit memory=1GB`.
  - A call of `limen_run` names the grants its program needs, each written as it was given to the server: `"grants": ["fs=./reports:ro"]`. One that was not given is refused, and the answer lists those that were. So a program has only what its call shows. It can be passed `args` and `stdin`, and be left `without` a clock, random numbers, input or signals.
  - The server takes `fs`, `folder`, `env`, `net` and `listen` grants, and none for other programs, C code or windows. A `limen.toml` in a directory above the program's grants it nothing.
  - The tools that read a program (`limen_check`, `limen_format`, `limen_lint`, `limen_caps`, `limen_type_at`, `limen_references`, `limen_rename`) stop after 30 seconds, or at 2 GB of memory.
  - `limen_test` holds each test's process to the server's limits too.
  - **The compiler is in the operating-system sandbox as well** (section 9), since a mistake in it could be put to use by the text it reads. While it builds, it and the C compiler it starts have no network, write only to a directory of the call's own and to a cache that only such builds use (the usual one's name with `-agent` after it), and read besides those only the system's directories and the C compiler's. The tools that read a program reach no network, write nothing, start nothing and read only the project (the directory of the nearest limen.toml at or above the working one, else the working one, unless that is `/` or the home directory) and the packages it uses. The compiler gets the variables a build reads, and no others of the server's. The program is then started in a sandbox made from its grants, whatever the compiler made. On macOS the compiler also sees the names of the files in the directory the server runs in, and while it builds reads and writes the user's temporary directory, which the system's C compiler needs.
  - A compiler taken over like that could still use processor time and disk until the call ends, answer with something untrue, and make a program that keeps no limits but time.
- `limen caps PROGRAM [--json]`, of a program `limen build` made, prints the grants built into it (section 17), one a line: `built in fs=args:ro`; for one with none it says that it is given its grants when it starts. `--json` gives `{"built_in":["fs=args:ro"],"limits":[],"takes_grants":false}`.
- `limen caps FILE [--all] [--json]` lists each of the program's own functions (its modules' included) with its authority; `--all` adds those of the standard library and the dependencies, and `--json` always has them all. Functions the compiler writes, such as a JSON conversion's `json.to$1`, are never listed. It says for a capability held through a struct or enum which field holds it (`Net (via Client.net)`), and for a function with no capability whether it is `pure`, `pure if f is` (section 9) or `pure itself, runs callbacks`. After the functions come the grants, packages and `[modules]` lines of limen.toml, `module store: fs` (`"modules"` in `--json`). `limen explain CODE` explains an error.
- `limen caps [FILE] --diff COMMIT [--strict] [--json | --markdown]` says what the program can reach that it could not at COMMIT, a commit of its git repository, and what it no longer can. Like a pull request, it compares with the last commit that COMMIT and the one checked out have in common; the files on disk are the new side, committed or not. It compares:
  - each use of a field of `root` in the program's own code, with the `only`, `under`, `read_only` or `only_args` written right after it: `root.net.only("a.com")` to `root.net` is a gain, the other way round is not. Only the program's own code can hold `Root`, so nothing else reaches further. A capability narrowed later, `let net = root.net` and then `net.only(...)`, counts as all of it. What every program may do (stdout, stderr, stdin, clock, rand, signals) is left out;
  - `[grants]`, `[deploy.grants]` and the embed roots of limen.toml, where a grant within an older one is no gain;
  - what each package may take, and the C libraries it calls;
  - `[modules]`: a line that lets a module take more than the one it was under, or that is gone;
  - with module `kube`, the verbs and kinds that `limen deploy` would write the role for;
  - each of the program's own functions that takes a capability it did not take. One that only moved to another module does not count.

  Where it cannot tell that something is no more than before, it says that it is more; and when the program was not there, or does not check with this `limen`, all of it counts as added. Without a FILE it does this for each program of the project (its files with a `main`) and, for a package, its modules. The exit status is 0, or with `--strict` 1 when a permission is added. The action `AlfonsoCampodonico/limen-lang/actions/caps` puts the Markdown on a pull request.
- `limen derive FILE` prints what the `@derive`s of the file's own types wrote (section 4, Derive), in the order of the declarations: for each type a comment naming it and its derives, a line for each of `eq`, `ord` and `hash` saying that it is built in and nothing was written, and the `to_str`, `default` and `shape` functions as Limen (`fn default() -> Config { Config { name: "", port: 0 } }`, the function `default()` calls where a `Config` is expected; `fn shape() -> shape.Of[Config] { ... }`, the one `shape.of()` calls, in which the shape of another type with `@derive(shape)` is written `shape.of()`). In a program that does not use the `shape` module, `shape` has a line saying that nothing was written. The program must check first: with errors it prints them as `limen check` does and exits 1. A file without derives prints nothing. `limen caps` lists a derived `to_str` like any method, and not the default's function or the shape's.
- `limen search`, `limen add` and `limen index entry` use the package index (section 18).
- `limen compat [DIR] [--from VERSION] [--to VERSION] [--json]` compares a package with its last version and says what would break the programs that use it (section 18).
- `limen update`, `limen remove` and `limen deps` change and show the program's packages (section 18).
- `limen audit` finds the program's packages with known security problems (section 18).
- `limen doc FILE|MODULE... [--std] [--all] [--html] [-o OUT]` prints documentation built from doc comments (section 2) and signatures, as Markdown, or with `--html` as one self-contained page in the design of limen-lang.org (light and dark, nothing fetched; signatures highlighted, capability types marked). An argument that is not a file names a standard library module; `--std` documents all of them. It lists `pub` items and fields (everything with `--all`), with `// private fields` in place of a struct's others; methods appear under their type, and methods on a type the module does not declare (such as `Str`) get their own section. Files are parsed, not type-checked.
- **`gen`.** `limen gen SCHEMA [-o OUT] [--version V] [--client]` writes Limen types from a schema, as the `k8s` package's were written from Kubernetes's OpenAPI description, on stdout or into OUT: a file to keep with the program and generate again when the schema changes, not a step of the build. SCHEMA is YAML or JSON and holds either CustomResourceDefinitions (`apiextensions.k8s.io/v1`, any number of YAML documents) or one OpenAPI 3 description (`components.schemas`) or Swagger 2 one (`definitions`). For a CustomResourceDefinition, the version stored (or the one `--version` names) of each kind becomes a struct with `api_version`, `kind` and `metadata: Option[k8s.ObjectMeta]` and the other properties of its schema, a constructor that fills in the first two (`cron_tab(spec: Some(...))`), `path()` as the `k8s` package's kinds have it (namespaced or not, from the definition's `scope`), a function named by the definition's `plural` that gives the collection of its objects for `kube`'s typed calls, `pub fn crontabs(namespace: Str = "") -> kube.Collection[CronTab]` (without the parameter when the kind is in no namespace), and a `KindList` with `items`; each object inside the schema becomes a struct named from where it is (`CronTabSpec`, `CronTabSpecEnvItem` for the items of `env`). For an OpenAPI description each schema becomes a type named by the last part of its name (`io.k8s.api.core.v1.Pod` is `Pod`), and a `$ref` names that type. An object with properties is a struct with a field per property, in the schema's order, named in snake case with `@key` when that changes the name (`cron_spec: Str @key("cronSpec")`, `group_` for `group`), `Option` unless the property is required and not nullable, and a constructor taking the required fields in order and the others by name; `additionalProperties` with a schema is `Map[Str, T]`, and `true` or `{}` `Map[Str, json.Value]`; `allOf` joins its parts; `x-kubernetes-int-or-string` and the format `int-or-string` are `k8s.IntOrString`; an integer with a `minimum` or `maximum` is a refined type of its own (section 4), named as a struct made there would be (`pub type CronTabSpecReplicas = Int where 1..=10`, or `Port` for a schema called `Port`), and a string with a `minLength` or `maxLength` likewise (`Str where len 1..=63`), so decoding checks them; a string with a `pattern` is one too (`Str where matches "^v[0-9]+$"`, or `Str where len ..=20, matches "..."` with a length beside it), where a pattern that is not anchored with `^` or `$`, which a schema may match anywhere in the string, has `[\s\S]*` added at the open end, since a refined type matches the whole of it, and one that the `regex` module does not read (lookaround, `\p{L}`) or reads otherwise (`[[:alpha:]]`) stays in the comment; an exclusive bound (`exclusiveMinimum: true` beside it, or a number of its own as OpenAPI 3.1 writes it) moves the range one step in, and bounds that are not whole numbers, a range with nothing in it, or an `enum` beside them leave the type plain; a `oneOf` or `anyOf` whose branches are each a different one of string, integer, number and boolean is an enum with a variant per type and its own `@encode` and `@decode`, so in JSON and YAML it is the value itself; a schema with no type, `x-kubernetes-preserve-unknown-fields`, or a `oneOf` with objects among its branches is `json.Value`. A description becomes the comment above its type or field, and what the type does not hold (the values of an `enum`, a number's `minimum` and `maximum`, the lengths of lists and maps, a `pattern` left out of it, `format`, `default`, and a `oneOf` that only restricts an object) is on the comment's last line. A name that is taken gets a number (`ServicePort2`). The file uses `json`, `k8s` and `kube` only when it needs them, and a program using `k8s` lists the package in limen.toml (section 18). A schema it cannot read, a `$ref` to no schema of the file, and a version the definition does not have are errors, status 1. With `--client`, an OpenAPI 3 or Swagger 2 description's `paths` also become a client: `pub struct Client { net: Net, base: Str, headers: List[http.Header] }`, made by `client(net, base = ..., headers = [])`, where `base` defaults to the first server's URL (its variables at their defaults) or Swagger's scheme, host and basePath, and `headers` go with every request. When the description declares security schemes (`components.securitySchemes`, Swagger's `securityDefinitions`), the client also has `auth: List[Auth]` (`shop.client(net, auth: [shop.BearerAuth(token)])` in a program using the file as `shop`), where `pub enum Auth` has a variant per scheme, named by it in Pascal case: HTTP `bearer`, `oauth2` and `openIdConnect` hold a token sent as `Authorization: Bearer ...` (no OAuth flow is run), HTTP `basic` a user and a password, and `apiKey` a key sent as the header, query parameter or cookie the scheme names; schemes it cannot send (`mutualTLS`, other HTTP schemes) are named in its comment. Each request sends the credentials given for the schemes its operation's `security` lists (any of its alternatives), or the description's when the operation has none; `security: []` sends none, and a scheme with no credentials given sends nothing. `pub enum ApiError { Io(IoError), Status(Int, Str), Decode(Str) }` is for a request that could not be made, an answer whose status is not 2xx (with its body, not decoded), and a body that is not what the description says. When an operation documents a JSON body for a failed answer (a status, a range such as `4XX`, or `default`), `ApiError` also has `Failed(Int, T)`: the status and the body decoded as that response's type, or, when operations give several types, as `pub enum ErrorBody` with a variant per type, named by it. The response that decides is the first of the operation's that matches the status, exact statuses before ranges before `default`; a status the operation does not document, a response without a JSON body, or a body that does not decode stays `Status`. A generated type never takes the name of one of the language's own (`Error` is `ErrorType`). The client has a method per operation, named by its `operationId` in snake case or else by its method and path (`delete_items_item_id`), with its summary and description as the comment. The method takes the path parameters and the required query and header parameters in order, then a request body as `body` (`Option` unless required), then the optional parameters by name as `Option`s; a parameter's type is made as a property's is, so `limit` with a `maximum` is a refined type, and one written once for several operations (a `$ref`, or a path's own parameters) is one type named by it (`ItemId`). Path parameters are percent-encoded, a list query parameter is sent once per item, and a value that is not a string, number or boolean goes as its JSON. A JSON body is encoded with `json.encode` and any other content type is a `Str`; cookie and form parameters are left out. The result is the first 2xx response's JSON schema type, decoded, `Str` for another content type, and `()` when it has none. The file then uses `http` and `url` too, and a program calling the client grants `net` for the API's host. `--client` on CustomResourceDefinitions, or on a description without `paths`, is an error, status 1.
- **`gen` for a custom resource's types.** `limen gen FILE.lmn... [-o OUT] [--version V]` goes the other way: it writes the CustomResourceDefinition of a kind from its Limen types, so that the types are what one edits: `limen gen app.lmn -o crd.yaml`. As with a schema, OUT is a file to keep and generate again when the types change.

  ```
  // A program that runs as a Deployment.
  @tag("crd.short=ap")
  pub struct App {
      pub api_version: Option[Str] @key("apiVersion"),
      pub kind: Option[Str],
      pub metadata: Option[k8s.ObjectMeta],
      pub spec: Spec,
      pub status: Option[Status],
  }

  pub fn apps(namespace: Str = "") -> kube.Collection[App] {
      kube.collection("example.com/v1", "App", "apps", true, namespace, |v| json.from_value(v), |x| json.to_value(x))
  }

  pub type Replicas = Int where 0..=50

  pub struct Spec {
      // The image to run.
      pub image: Str @tag("crd.column"),
      pub replicas: Replicas @tag("crd.default=1", "crd.rule=self >= oldSelf // replicas can only grow"),
  }
  ```

  - The kinds are those that the file itself makes a `kube.collection` of, with plain strings, in a function whose result is `kube.Collection[App]`: that call has the group, the version, the kind, the plural and the scope. Kubernetes's own kinds, whose group has no dot, are passed over. The program must check.
  - Several files, or several collections of one kind, are versions of it in one definition. Objects are stored in the one `--version` names, or else the first.
  - The schema is that of the JSON a type is written as. `Int`, `Float`, `Bool` and `Str` are `integer`, `number`, `boolean` and `string`, a fixed-size integer has its range, and a refined type its `minimum` and `maximum`, its `minLength` and `maxLength` (which the API server counts in characters, and Limen in bytes) and its `pattern`; a distinct type is written as its base, with the limits of its `where`. `List[T]` is an `array`, `Map[Str, T]` an `object` with `additionalProperties`, and a struct an `object` with `properties`. An enum whose variants hold nothing is a `string` with their names, or `@key`s, as its `enum`, and one whose variants all hold one value an `object` with exactly one of them as its property; an enum with both is an error, and so is one with `@tagged`, as such a schema cannot say which fields go with which variant. `json.Value` is `x-kubernetes-preserve-unknown-fields`, `k8s.IntOrString` is `x-kubernetes-int-or-string`, and a type with `@encode` is what it is written as. Types of the `k8s` package go in like one's own (`Option[k8s.ResourceRequirements]`).
  - A field is `required` unless it is an `Option` or has a default. A field with a default needs no `Option`: the API server fills it in, so the program always finds it.
  - The comment above the struct, a field or a field's type is the `description` that `kubectl explain` shows. Those of packages are left out, as they would make the definition larger than `kubectl apply` takes. One that is still over 256 KB, such as a kind that holds several `k8s.PodTemplateSpec`, goes in with `kubectl apply --server-side`.
  - A `status` field gives the kind its `status` subresource, and must be an `Option`, since an object has none when it is made. `@deprecated` on the struct marks the version deprecated, with its message.
  - A type that holds itself, a secret (`secret.Secret`), a map whose keys are not `Str` and what has no JSON form are errors, status 1, with their place in the file.
  - What a type does not say is in a `@tag`. Another word that starts with `crd.` is an error.

    | On a field | |
    |---|---|
    | `crd.default=VALUE` | its default: the text itself for a string, and JSON for anything else, which a raw string holds as it is (`` @tag(`crd.default={}`) ``). It must be a value that the schema takes |
    | `crd.rule=EXPRESSION // MESSAGE` | a validation rule in CEL, with what the API server says when it is false; also on any struct. There may be several |
    | `crd.column`, `crd.column=NAME`, `crd.column=NAME: PATH` | a column of `kubectl get`, named after the field or NAME. PATH is a part of the field: `crd.column=Ready: [?(@.type=="Ready")].status` on a list of conditions. A kind with columns also gets `Age`, the last |
    | `crd.wide`, with the same forms | a column that only `kubectl get -o wide` shows |
    | `crd.enum=1,2,4` | the values it may have |
    | `crd.items=1..=32` | how many items a list or a map has; either end may be left out |
    | `crd.keys=type` | the fields that tell the items of a list apart, for server-side apply (`x-kubernetes-list-map-keys`) |
    | `crd.set` | no item is in the list twice |
    | `crd.format=date-time` | the `format` of a string |
    | `crd.scale` | on the replicas asked for in `spec`, those there are in `status`, and a `Str` of `status` with the pods' selector: the `scale` subresource, for `kubectl scale` and autoscalers |

    | On the kind's struct | |
    |---|---|
    | `crd.short=ap,app` | short names for `kubectl` |
    | `crd.categories=all` | the categories it is listed in |
    | `crd.convert=NAMESPACE/SERVICE:PORT` | the Service that converts between versions, with `kube.convert` (section 19, kube) |
- **`gen` for C.** `limen gen HEADER.h --lib NAME` writes the `foreign` block (section 9) of a C library from its header, so that nobody writes it by hand: `limen gen zlib.h --lib z -o zlib.lmn`. As with a schema, OUT is a file to keep and generate again when the library changes. No C compiler is needed: the command reads the header itself, for the platform it runs on, with the macros gcc and clang predefine. The header is a path, or a name looked for among the system's headers as `#include <...>` looks for it (`CPATH` and `C_INCLUDE_PATH`, `/usr/local/include`, `/usr/include` and its directory for the platform; on macOS also Homebrew's directory and the SDK's, `SDKROOT` when it is set), after each `-I DIR`; `-D NAME[=VALUE]` defines a macro first. A program calls the functions with the grant any foreign call needs (`zlib.crc32(root.foreign, 0, data, n)`, with `--grant foreign=z`).
  - It writes what belongs to the header: what it declares, and what the files it includes with quotes or from a directory of its own private parts (`<bits/...>`) declare. A header it includes with angle brackets is read for its types; for that one's functions, run `limen gen` on it. Functions keep their C names, with the C declaration as a comment above each. Names that start with `__`, and macros that start with `_`, are the C library's own and are left out without a word.
  - Constants are functions with no parameters, `zlib.Z_OK()`: every `enum` value, and every macro whose value is a constant expression, a string or a pointer constant. Those that are true on this platform are the ones written.
  - A number becomes the type of its size and sign (`long` is `Int`, `unsigned` is `UInt32`, an `enum` `Int32` or `UInt32`), and `size_t`, `ssize_t` and `ptrdiff_t` become `Int`, as lengths are. A struct passed or returned by value is written as a struct when section 9 allows its fields. A result `const char *` is a `Str`, and any other pointer a `Handle`.
  - What a pointer parameter points at does not say what C does with it, so the command takes the usual meaning: `const char *` is a `Str`, any other `const` pointer to numbers or to `void` is `Bytes`, `char *` or a pointer to bytes is `mut Bytes`, a pointer to another number or to a pointer is a `mut` parameter (which is right whether C reads it, writes it or both), a function pointer is a callback, and `void *` and pointers to structs are a `Handle`. `--as FUNCTION.PARAMETER=KIND` says otherwise for one parameter, where KIND is `Handle`, `Str`, `Bytes`, `mut Bytes`, `mut` (also for a struct that can be passed by value), `Out` or `Kept`, and `--as FUNCTION=Str` or `=Handle` for a result; `--blocking F,G` declares those functions `blocking`. The options are repeated in the file's first line, so that the command can be run again as it was.
  - The end of the file says what was left out and why: a function with a `long double`, `va_list` or a struct that cannot be passed by value, one that is `inline` in the header, variables, macros with arguments, and any declaration the command could not read. A comment before it gives the size of each of the header's structs and the offset of each field, for a struct that C reads or writes through a pointer.
  - The command cannot check the header against the library that is linked, nor know who frees a pointer or how long C keeps one. Read what it chose for the functions you call, as you would a declaration written by hand.
- `limen new DIR [--web | --api | --app | --operator]` writes a project to start from into DIR, which must not exist or be empty; its name is DIR's last part (letters, digits, `-` and `_`). Without an option: limen.toml, main.lmn with a test, and a README. With `--web`, a small website with a login: main.lmn routes requests with `http.route`, pages.lmn embeds `pages/` (plain HTML inside `pages/layout.html`) and `assets/` (the stylesheet of limen-lang.org, the mark, the fonts it serves itself, a theme switch), and accounts.lmn has the pages to make an account, sign in and sign out, on `password`, `session` and a SQLite database in `data/`. Its limen.toml grants `listen`, `fs = "data"` and `env = "ADDRESS"`, which names another address to serve on. With `--api`, a JSON API over Postgres: main.lmn has the settings, logs, metrics and the start and stop, api.lmn the routes and store.lmn the queries, whose tests are skipped until limen.toml's `[test]` names a Postgres. It listens on `0.0.0.0:8080`. With `--app`, an API and its page in TypeScript, served by one program: todos.lmn has the routes (`api`, section 19) and their queries on SQLite, web/ is a Vite project whose `src/api.ts` the program writes (`npm run client`), and what `npm run build` makes of it is embedded; a test says when `api.ts` is out of date. With `--operator`, a Kubernetes operator on `k.operate` (section 19) for a resource of your own: crd.yaml describes it, app.lmn has its types (`limen gen crd.yaml`), and main.lmn makes a Deployment and a Service for each. It depends on the `k8s` package, so its first build fetches that with git. Each of the four has a `[deploy]` table, so `limen deploy` makes its image and what runs it in a cluster; `--operator` has those files already, and a test of its role. The name of `--api` and `--operator` has to be one Kubernetes takes: lowercase letters, digits and `-`, a letter first, 63 at most. All of them pass `limen test`. What the files say can change in any release.

```limen
// Geometry helpers.

// A point on the plane.
pub struct Point {
    // Distance from the left edge.
    pub x: Float,
    pub y: Float,
}

// How far `self` is from the origin.
pub fn norm(self: Point) -> Float {
    (self.x * self.x + self.y * self.y).sqrt()
}
```

## 18. Modules and packages

### Modules

```
use json                  // json.lmn next to this file, a dependency, or the standard library
use util/strings          // util/strings.lmn under the package's root, used as `strings`
use text as t             // the standard library's text, used as `t`

pub fn load(text: Str) -> Result[json.Value, Str] {
    json.parse(text)
}
```

- `use NAME` makes module `NAME` available in this file. It looks for `NAME.lmn` next to the file, then at the package's root, then a dependency named `NAME` in the limen.toml of the package the file belongs to, then the standard library. A file never imports itself.
- A module can be in a subdirectory: `use util/strings` is `util/strings.lmn` from the package's root, the directory of the main file (for a dependency, of its own module). When there is no such file, `use aws/s3` is module `s3` of the dependency `aws`, if that package lists it (`modules`, below). No standard library module has a `/` in its name. The file uses it by the last part of the path, `strings.shout(s)`. Inside `util/strings.lmn`, `use inner` finds `util/inner.lmn` beside it first, then `inner.lmn` at the root, so a module in a subdirectory reaches the root's modules with a plain `use`. The module's name in the program is its path, `util/strings.shout` in messages and in `limen caps`. A file with no `main` cannot be a program, only a module, so when one in a subdirectory of a package is the file a command is given (`limen check util/strings.lmn`, `limen test util/strings.lmn`, or the whole project), it is loaded as the package loads it: from the root, the directory of the limen.toml above it, so its `use util/more` and plain `use`s find what they find when the program uses it.
- `use PATH as NAME` gives the module a name of the file's own: `use json as j` then `j.parse(text)`, and `use util/json as ujson` beside `use json`. The name is the file's alone; other files use the module by their own. Two `use` lines that give one name to two modules are E0407.
- A standard library module's `use NAME` always means the standard library's `NAME`, so no file or dependency of the program changes what the standard library does. A program can then hold a module `NAME` of its own (a file or a dependency) and the standard library's at once: its own is `NAME`, and the standard library's is named `std/NAME` wherever the program shows names, in messages, in types (`std/url.Url`) and in `limen caps`. The two never meet: natively each module's functions have C names of their own.
- A module is a file, and belongs to the package it was found in: each file's `use NAME` means the `NAME` that file finds, so two packages can each have a private module `util.lmn`, and a program's own `json.lmn` is not what `use json` means inside a dependency. When modules of one name meet in a program, the plain name is the program's own module's, else that of the package named so, and a package's other modules are named `PKG/NAME` wherever the program shows names (`fetch/util.T`). A file two packages share is one module.
- Refer to a module's items as `NAME.item`: functions `json.parse(s)`, types `json.Value`, struct literals `json.Field { key, value }`, variants `json.Num(1.0)` or, with the enum too, `json.Value.Num(1.0)`, and patterns `json.Num(x)` and `json.Value.Num(x)`. A function can be used as a value: `let f = json.parse`.
- Only items marked `pub` (`pub fn`, `pub struct`, `pub enum`) can be used from another module (E0402). The variants of a `pub` enum all can, and the fields of a `pub` struct only when they are `pub` too (below). A variant may have the name of a type of its module, as in `pub enum Window { Window(Str) }`: `ui.Window("A")` is then the variant, and `ui.Window` where a type is written the type.
- Inside a module, its own items are used unqualified. It cannot name the main file's: a function or type two files need goes in a module both `use`, or a function is passed as a parameter (E0101, E0102). A local variable shadows a module name.
- Variants are matched by name, so `match v { Num(x) => ... }` works without the module prefix when the type is known.
- `test` blocks in a used module are not run; `limen test` runs the tests of the file you give it.
- Modules can use each other, including in cycles. Type names print with their module: `json.Value`.

### Private fields

```
pub struct Queue {
    pub name: Str,
    items: List[Int],
}

pub fn new(name: Str) -> Queue {
    Queue { name, items: [] }
}
```

A field without `pub` is private to the file that declares the struct: only the code there can name it. Elsewhere,

- reading or assigning it, naming it in a pattern or a `with`, or passing it as `mut` is E0402, with a fix that marks it `pub` when the struct is in the program's own files. A name is looked up among what the file can use, so a private field never hides a method or a promoted field of the same name, and only a name found nowhere else is reported as private;
- a literal, `queue.Queue { ... }`, is E0402 when any field is private, since it must set every field; the note names the module's functions that make one. `{ q with name: "b" }` copies a value whole, private fields included, and may change the `pub` ones;
- a pattern must end with `..` when there are private fields (E0206, with a fix);
- everything that names no field works as everywhere: passing and storing a value, printing it, `==`, `<`, `sort()`, using it as a map key or a `dyn` value. `limen caps` still shows the private field that holds a capability, since it says what the code can do;
- the conversions of `json`, `yaml`, `toml`, `sql`, `postgres`, `mysql`, `protobuf` and `grpc` read or build every field, so a type that holds a struct with a private field is E0212, unless the struct or a type around it has `@encode` and `@decode` (section 19), which are its module's own. A module converts its own types freely. Shapes follow the same rule (section 4, Derive).

### Types that may grow

```
pub struct Request {
    pub method: Str,
    pub path: Str,
    ..
}

pub enum Level {
    Debug,
    Info,
    ..
}
```

A `..` after the last field or variant says that the type may gain more, so that other modules leave room for them and adding one breaks no one. In its own module it means nothing. Elsewhere,

- a literal of the struct is E0406: call a function of its module that makes one, start from `default()` when it derives it, or copy one with `with`;
- a pattern for the struct must end with `..` (E0206);
- a `match` on the enum needs an arm for the variants it does not know, `_` or a name, wherever in the pattern the enum is: "`log.Level` may gain variants, so this `match` needs an arm for the others" (E0204, with a fix). That arm is never reported as one that cannot match (W0002) when the others name every variant of today. Building a variant and comparing with one are unchanged;
- conversions and shapes are unchanged: data that grows is what they are for.

What a module may change in a `pub` type without breaking the code that uses it:

| Change | Breaks other modules |
| --- | --- |
| a field becomes `pub`; `..` is removed | no |
| a new field, in a struct with a private field or `..` | no, unless it takes away `==`, an order or use as a map key, or holds a capability |
| a new private field in a struct that had none, when others convert it | yes: give the type `@encode` and `@decode` |
| a new field in any other struct | yes |
| a new variant in an enum with `..` | no |
| a new variant in any other enum; `..` added to a type | yes |
| a field stops being `pub` | yes |

### Packages and capabilities

A limen.toml next to the program (or in a parent directory) lists the program's own grants, its dependencies, and what each may do:

```
[package]
name = "app"

[grants]                                           # what `limen run` grants the program
fs = "data:ro"
net = ["api.github.com"]
env = ["HOME", "LANG"]

[test]                                             # what its tests may reach, if they ask
net = "127.0.0.1:5432"

[dependencies]
json2 = { path = "vendor/json2" }                  # pure: no capabilities
fetch = { path = "../fetch", caps = ["net"] }
color = { git = "https://example.com/color.git", tag = "v1.2.0" }
yaml = { git = "git@example.com:me/yaml.git", commit = "3f9c2e1d7a" }
pdf = { git = "https://example.com/tools.git", dir = "packages/pdf", tag = "v1.2.0" }

[caps]                                             # what packages that those bring may do
socket = ["net"]

[modules]                                          # what the program's own modules may take
pricing = []                                       # pricing.lmn only computes
store = ["fs"]
"handlers/*" = ["net"]                             # every module in handlers/
"*" = []                                           # every other module

[embed]                                            # what `embed` may read besides the package
roots = ["../assets"]

[sql]                                              # the tables its queries are checked against
postgres = "migrations"
```

- `[package]` takes `name`, and optionally `version`, `description`, `edition` (the edition the package's files are written in, `"2027"` when it names none) `limen` (the oldest release it builds with; section 20 has these two) and `modules` (the files besides `NAME.lmn` that whoever depends on the package may use).
- `[grants]` takes `net`, `fs`, `folder`, `listen`, `env`, `exec`, `foreign` and `ui`, each a string or a list of strings written exactly like the text after `--grant KIND=` (`exec = ["git status|log", "make"]`; an empty argument prefix or prefixes for `*` are E0321). `limen caps` lists them, narrowing included (`grant exec=git status|log`, `"grants"` in `--json`). `fs` takes one directory, relative to limen.toml, or `args` for the files the command line names (section 9), with an optional `:ro`; `folder` takes `NAME=DIR` or `NAME=DIR:ro`, also relative to limen.toml, for `root.folder(NAME)`. Stdout, Stderr, Stdin, Clock, Rand and Signals are always granted, so listing them is an error. Flags on the command line add to these grants.
- `[test]` takes `net` and `env`, written as in `[grants]`: what tests that ask for `net: Net` or `env: Env` reach (section 12, Real servers).
- `[board.NAME]` describes a microcontroller that `--target NAME` builds for (section 17, Microcontrollers). Only the program's own counts.
- `[app]` says what the program is called as an app for macOS or iOS: `name`, `id`, `icon` and `version` (section 17, Apps for macOS and Apps for iOS). Only the program's own counts.
- `[deploy]`, `[deploy.grants]`, `[deploy.env]`, `[deploy.files]`, `[deploy.services]` and `[deploy.rbac]` say what `limen deploy` needs to know to run the program in Kubernetes (section 17, A program in Kubernetes). Only the program's own count.
- Grants belong to the program being run: only the limen.toml found for the main file is read for them. A dependency's own limen.toml never grants anything, so adding or updating a dependency cannot widen what the program may do. A dependency gets capabilities in exactly one way: your code passes them to it, and only of the kinds its `caps` allow. `[grants]` decides what reaches `main`; `caps` decides which of those may cross into each dependency.
- `[embed] roots` lists directories, relative to limen.toml, whose files the program's own files may `embed` besides those of its package (section 11). Each must exist and be a directory, links followed (E0321 otherwise). Like grants, they belong to the program: a dependency embeds only its own directory's files, and a dependency whose limen.toml has an `[embed]` table is E0321. Embedding reads files at compile time, not at run time, so a root grants the program nothing when it runs; it only decides what can be built into it.
- A dependency is a directory holding `NAME.lmn`, plus any modules that file uses from the same directory. A program that lists it writes `use NAME`; the package's other modules are its own, except those its limen.toml lists: with `modules = ["s3", "util/dates"]` in its `[package]`, `use NAME/s3` is `s3.lmn` of its directory, used as `s3`, and any other `use NAME/x` is E0401. Only the modules a program uses are loaded and checked, so a package of many parts costs a program the parts it uses. `caps` holds for the whole package. It cannot be named `std`, which is the standard library's prefix (E0321).
- `caps` lists what the dependency may use: `net` (Net, Conn and UdpConn), `listen` (Listen, Listener, Conn, UdpListener and UdpPeer), `fs`, `stdout`, `stderr`, `stdin`, `clock`, `rand`, `env`, `exec`, `signals`, `ui`. The default is none. No dependency can take `Root`, and `caps` cannot give `foreign` (E0321); for a dependency named in `[trust] foreign`, `"foreign=LIB"` (`"foreign=z,sqlite3"`) limits the C libraries it may reach (section 9).
- `[modules]` limits what the modules of your own program may take, with the words of `caps`. A line names a module by its path from limen.toml without `.lmn` (`store`, `"util/dates"`), every module in a directory and those under it (`"handlers/*"`), or every module (`"*"`). The line that names a module counts for it, else that of the nearest directory, else `"*"`; a module that no line is for may take anything, as does one in a program without the table. So `"*" = []` is the strict form: a new module takes nothing until limen.toml says so.
  - A function of a limited module that takes a capability its line lacks is E0320, reported where the function is. What counts is what counts for a dependency: a capability held by a struct or an enum it takes, one that a closure it writes is handed, one in a channel or a `Shared` it returns, and one given to its bounded type parameters (section 9). A closure or a type with methods of its own that another module of the program passes to it needs nothing. A method counts for the file it is written in.
  - A limited module can never take `Root`. It can be let call C: `foreign` for any library, `foreign=z` for the ones named. `mmio` also lets it declare a `device` or a `chip`.
  - A file with a `main` is a program, which is handed all that the program may do, so no line is for it. Nor is one for tests: a test in a limited module may ask for any capability a test can have, and only the module's functions are held to its line. A module checked or tested by itself has the limit it has in the program.
  - A line must name a file or a directory that is there (E0321), so that renaming a module cannot lose its limit without a word. Only the program's own limen.toml counts, for its own modules; the limits a dependency has for its modules are checked where that package is.
  - Like `caps`, a line is an upper bound on kinds. What a module gets is what it is passed, `fs.under("data").read_only()` say.
- `[sql]` has each query of the program's own modules checked against its database's tables when the program is checked or built: `postgres`, `mysql` and `sqlite` name where the SQL that makes them is, relative to limen.toml (section 19, Queries checked against the tables). Only the program's own counts.
- `[trust] foreign = ["name", ...]` names the dependencies, and the packages they bring, that may call C: declare foreign blocks and take `Foreign`, and those that may declare a `device` or a `chip`, whose addresses nothing can check (section 4, Devices). Calling C is full trust, since C code is outside every capability check, so it is a separate, explicit list rather than one more cap, and only the program's limen.toml can hold it. An untrusted dependency that calls C is E0320. limen.lock gets a line per trusted dependency that calls C, `foreign NAME LIB,LIB`, written on the first build; when an update makes the dependency declare a library the line does not have, the build stops (E0324) until you review it and delete the line.
- Limen has no ambient authority, so a dependency can only use a capability that the program hands it: as a parameter of a function or of a closure it wrote, through a channel, or as the type for a bounded type parameter. The checker sees each of those in the types, and rejects the program (E0320) if a dependency's function takes a capability it was not granted, counting those held by the structs and enums it takes (the note names the field, `through Ctx.fs`; section 9 has the rest). Granting is still only an upper bound: at run time the dependency gets exactly the capabilities you pass it, which can be narrowed with `only` and `under`.
- A dependency is a local directory (`path`) or a git repository (`git`) at a `tag` or a `commit` (lowercase hex, at least 7 characters). The URL is `https://`, `http://`, `ssh://`, `git://`, `file://` or `user@host:path`. No registry holds the code: the URL is the name of the source, and the package index (below) only points at URLs.
- `dir` after `git` is for a package that is one directory of its repository, written from the repository's top as `packages/pdf`: names of letters, digits, `_`, `-` and `.`, none of them `..` (E0321). Without it the package is the repository's top. The package is then that directory alone: nothing else of the repository is kept, hashed or reachable from it, a link is not a directory, and a `path` in its limen.toml names a directory inside it. A package beside it is asked for with `git` and `dir` too. The packages of one repository share its tags, and the same name in another directory is another package.
- A git dependency is fetched with the `git` command into a cache, one directory per commit: `$LIMEN_CACHE`, else `$XDG_CACHE_HOME/limen`, else `~/.cache/limen`. Fetching needs no grant because it happens in the compiler, before the program exists; `limen lsp` and `limen mcp` never fetch, and report a dependency that is not cached yet (E0322).
- `limen.lock`, next to limen.toml, is written by the commands that produce something, `limen build`, `limen run` and `limen test` (and `limen add`), the first time they meet a new git dependency or a new trusted one that calls C, and should be committed. `limen check`, `limen caps` and the editor and agent servers read it and never write it: a check of a project whose lock is missing a line passes or fails as the build would, and leaves the file as it is. It holds one line per git dependency: name, URL, `tag:NAME` or `commit:HASH` as written in limen.toml, the full commit, and a BLAKE2b hash of the dependency's files:

  ```
  color https://example.com/color.git tag:v1.2.0 8d022128f5f177019f1e6aed46f75c93c90815f1 blake2b:5fea136b...
  ```

  A package with a `dir` has it after the hash. Every git package of the program has a line, listed in limen.toml or not. Every build uses the locked commit, even if the tag has moved since, and checks the cached files against the hash (E0323). To update a dependency, change its `tag` or `commit`, or delete its line; limen fetches it and rewrites the line.

### Packages with dependencies of their own

A package's limen.toml lists its dependencies as a program's does, and a program that uses the package need not list them:

```
[dependencies]
color = { git = "https://example.com/color.git", tag = "v1.2.0" }     # v1.2.0, or later and compatible
yaml2 = { git = "https://example.com/yaml2.git", commit = "3f9c2e1" } # exactly this commit
mine = { path = "parts/mine" }                                        # this directory
```
- **`gen` for a microcontroller.** `limen gen CHIP.svd` writes the devices of a chip (section 4, Devices) from the CMSIS-SVD file its maker publishes: a `device` for each kind of peripheral, a `bits` type for each register with fields, an enum for a field whose values have names, and a `chip` with each peripheral at its address and each interrupt at its number. `limen gen RP2350.svd --only UART0,DMA -o rp2350.lmn` writes two of them; without `--only`, all.
  - Names are the file's, in small letters for registers and fields (`UARTDR` is `uart0.uartdr`) and in capitals for types. Peripherals derived from one another are one device: `UART0` and `UART1` are both a `Uart`. Registers numbered from 0 that are alike are an array, `CH0_CTRL` to `CH15_CTRL` `dma.ch[i].ctrl`.
  - A register that is only read or only written says so. A field of one bit is a `Bool`, and its named values are in its comment. What reading or writing changes besides (`readAction`, `modifiedWriteValues`) is in the comment too.
  - The file does not say which registers hold an address that the hardware reads or writes, and those have to be `Addr` for a program to be safe. `gen` takes the whole-word registers whose names say it (`READ_ADDR`, `M0AR`, `TXD_PTR`), lists them at the top of what it writes, and takes others with `--addr PERIPHERAL.REGISTER,...`. Compare that list with the chip's manual.
  - What Limen has no form for, a register of 64 bits or one that is where another is, is left out, and named at the top.
- **Versions.** A version is a tag `v1.2.3` (the `v` and the last numbers are optional), with an optional pre-release `-rc.1`, which comes before the version without it. `tag` asks for that version or a later **compatible** one: one with the same first number, or, while that is 0, the same second. `v1.4.0` does for `v1.2.0`, `v2.0.0` does not, nor does `v0.4.0` for `v0.3.0`. A tag that is not a version does only as itself, and a `commit` only for the same commit.
- **Choosing.** A program has one version of each package: the latest that the program, or any package in it, asks for. The compiler starts from the program's lines, reads the limen.toml of each package at the version chosen so far, and repeats until nothing changes. No version is chosen that nobody wrote down, so a new release changes no build. A package is known by its name, and one repository has the same name however its URL is spelled (scheme, user, `.git` and a final `/` do not count).
- **The program decides.** When the program's own line for a package has `commit` or `path`, that is what every package gets, whatever it asks for. When what is asked for does not fit together, E0325 says who asks for what, and gives such a line. Packages that depend on each other in a circle are E0326.
- **Who may `use` what.** A package's files use the packages its own limen.toml lists, and the program's files those the program lists: a package that another one brings is E0401 in the program, with the line to add. A package that uses one it does not list is E0401 too, even when the program lists it: "package `old` uses `color`, which its own limen.toml does not list", naming the limen.toml to add it to.
- **Capabilities.** Only the program's limen.toml grants. The `caps`, `[caps]`, `[trust]` and `[grants]` of a package's own limen.toml are for building it alone, and count for nothing in a program that uses it. A package the program does not list may take no capability until `[caps] NAME = [...]` says so (the words are those of `caps`), nor call C until `[trust] foreign` names it, and is E0320 as any dependency is. A name in `[caps]` or `[trust]` that no package has is E0321, since the next package of that name would get the permission; so is one in `[caps]` that `[dependencies]` lists. When such a package comes from another repository than the one in limen.lock, the build stops (E0323) until its line is deleted there.
- **What is read.** Of a package's limen.toml only `[package] name` and `[dependencies]` are read; tables and fields this compiler does not know are skipped there, so a package can use a later version's. When the package came from git, a `path` in it must be a directory of its own repository, links followed, and a package fetched from another host cannot ask for a `file://` URL (E0321).
- **limen.lock** is used first: when the versions it has are still what the rule above gives, nothing else is fetched. Otherwise they are chosen again, keeping the commit of every tag it has.

`limen caps` ends with a line for each package, `package socket v0.2.1 (from fetch): net`, with what limen.toml lets it take and the C libraries it calls (`"packages"` in `--json`).

Three commands work on the nearest limen.toml and its limen.lock. `update` and `remove` write them only when the packages fit together, change nothing else in limen.toml, and never grant: when a package takes more than it may, they say which line to write, and the program does not build until you do.

- `limen update` takes every listed package that has a `tag` to its latest compatible version, and names a later one that is not compatible. `limen update NAME` takes one, and `limen update NAME@VERSION` goes to that version, compatible or not, also from a `commit`. The versions are the tags of the package's repository (`git ls-remote`), so it need not be in an index; pre-releases are taken only by name. Naming a package that the program does not list gives it a line in `[dependencies]`, with what `[caps]` let it take. It prints each version that changed, and each package that came or went.
- `limen remove NAME` deletes the line of NAME and, for each package that the program no longer has, its names in `[caps]` and `[trust]` and its lines in limen.lock. A package that another one still brings stays in the program, and may use nothing.
- `limen deps` prints the packages as a tree, each with its version and what it may use, and `limen deps NAME` every way NAME comes into the program, with the version asked for there.

### The package index

A package index is a list of packages to search and add, not a place that stores them: each entry names a git repository and a tag, with the capabilities the package needs. There is no service and no account. The index is a git repository (or a local directory) of `.toml` files, one `[[package]]` table per version:

```
[[package]]
name = "color"
git = "https://example.com/color.git"
tag = "v1.2.0"
commit = "8d022128f5f177019f1e6aed46f75c93c90815f1"
description = "Colors for terminal output"
caps = ["stdout"]
```

- A package that is one directory of its repository has that too, `dir = "packages/color"`. `commit` is the commit the tag pointed at when the entry was written. `caps` are written as in limen.toml, plus `foreign` for a package that calls C. `description` and `caps` may be left out (no description, no capabilities). A field a compiler does not know is skipped.
- The index is `https://github.com/AlfonsoCampodonico/limen-index.git`, a git repository cloned each time `limen search` or `limen add` is run; each says on stderr which index it fetches. `LIMEN_INDEX` names another: a git URL, a directory (every `.toml` file at its top) or one file. Empty is the same as unset. An index that cannot be reached is an error, never an empty result.
- `limen search [WORDS...]` lists the packages whose name or description contains every word (ignoring case), each with its description, its latest version and its capabilities. Versions compare as above, so `v1.10.0` is newer than `v1.2.0`.
- `limen add NAME[@VERSION]` adds the latest version, or the one named (`color@1.2.0` or `color@v1.2.0`), to the nearest limen.toml (a new one in the current directory if there is none) as `NAME = { git = "URL", tag = "TAG", caps = [...] }` (with the entry's `dir`), with `caps` exactly what the index lists, and prints those capabilities: they are what you are granting. Before writing anything it fetches the tag and refuses when the tag no longer points at the indexed commit (it was moved), or when the package's code takes a capability the index does not list (the same check as E0320, with `caps` set to the index's list). It writes the checked commit to limen.lock. It never grants `foreign`: for a package that calls C it says so, and the program does not build until you add `[trust] foreign = ["NAME"]` yourself. The packages NAME brings are fetched too, at the versions the program will get, and listed; each that takes a capability gets a line in `[caps]`, which is printed as what you are granting, and one that calls C is named. When anything is wrong, neither file is written.
- `limen index entry [DIR]`, run in a package's directory, the top of a git repository or one in it, prints the entry for the tag on the current commit: the name (limen.toml's `[package] name`, else the directory's), the URL of the `origin` remote, the directory when it is not the top, the tag and commit, limen.toml's `[package] description`, and the capabilities its functions take, computed from the code. It refuses uncommitted changes in that directory, an untagged commit, a `path` dependency outside it, and a package that does not check, which includes one that uses a package its limen.toml does not list (E0401). Publishing a version is adding that entry to the index, for example in a pull request. When the version breaks programs that use the last compatible one (below), a warning on stderr says how; the entry is printed all the same.

### What breaks the code that uses a package

`limen update` takes programs to a later version with the same major number (while that is 0, the same minor one) without asking, so a version that breaks them needs another one. `limen compat [DIR]`, run in a package's directory, compares the files on disk with the package's last version, the latest version tag among the commits that the one checked out has behind it; when that commit has a version tag itself and nothing was changed since, with the version before that one.

```
$ limen compat
These changes to `fetch` since v1.2.0 break programs that use it:
  - `fetch.get` takes a new parameter, `tries: Int`, which has no default  (fetch.lmn:1)
New: `fetch.put`

The next version has to be v2.0.0 or later: `limen update` takes programs to a version compatible with v1.2.0 without asking.
```

- Both sides are checked as a program that uses the package checks it, and compared by their types, so a type written in another way, moved to another file with an alias left in its place, or a parameter of a generic function with another name is no change. What a function does is not compared.
- `--from VERSION` names another version to compare with, and `--to VERSION` says which one this will be. Without it that is the tag on the commit checked out, if it has one.
- The exit status is 1 when something breaks and the version is not known to say so: with `--to v2.0.0` after v1.2.0 it is 0. It is 2 when there is nothing to compare: not a git repository, a version that does not exist, or a side that does not check with this `limen`. A package without a version yet has status 0.
- `--json` prints one object: `package`, `from`, `to` (or null), `new_package`, `ok` (status 0), `breaks` and `some_uses`, each a list of `{"what", "file", "line", "gone"}` (the line is the last version's when `gone`), `added`, `deprecated`, and `next_breaking`, the first version that may break.

What the package's modules let others use is every `pub` item of its `NAME.lmn` and of its other modules, with their `pub` fields and methods. A change breaks the code that uses it, or only some uses of it, which are listed apart and leave the status 0:

| Of | Breaks | Breaks only some uses | Breaks nothing |
| --- | --- | --- | --- |
| anything | gone, or no longer `pub`; another kind of thing; for fewer platforms | | new, unless it is named below; deprecated |
| a function or method | a parameter that is new without a default or comes before older ones, gone, renamed, moved, `mut` now, of another type, or without its default; another result; a new bound on a type parameter | a new last parameter with a default, where the function is used as a value or is called with a closure after its arguments; a new `requires`; a result that is a wider type, in a `let mut` | types made generic, a bound less |
| a type | other type parameters; `==`, an order, use as a map key or a derive lost; a capability held now | fields or variants in another order; another `@key`, number, `@tagged` or place in a `bits` | |
| a struct or enum | as the table of "Types that may grow" has it; a field or a variant's values of another type | | |
| an interface | a new method without a default, a method with another signature or other parameter names, a default gone | a new method with a default, for a type with a method of that name | |
| a refined or distinct type | a narrower range, another pattern or base; one made the other; a `where` that a distinct type gains or loses | | a wider range |
| a type moved elsewhere with an alias in its place | where it was open to others: building it, its variants and `from`, which an alias does not have | its patterns, otherwise | types, fields and methods used through the alias |
| the package | a capability it did not take, or C it did not call: a program has to grant it | a version of another package that is not compatible with the one it asked for; a newer `limen` | fewer of either |

Where it cannot tell that two types go together, it says that the change breaks.

The index also lists known security problems of its packages, in the `.toml` files of its directory `advisories`, one `[[advisory]]` table for each:

```
[[advisory]]
id = "LIMEN-2027-0001"
package = "color"
affected = ["..<v1.2.1", "v2.0.0..<v2.0.3"]
severity = "high"
title = "Escape codes in a name reach the terminal"
url = "https://example.com/color/advisories/1"
```

- `package` is a name in the index. `affected` lists the versions that have the problem: `v1.0.0..<v1.2.1` is from the first to before the second, `v1.0.0..=v1.2.0` has the second too, `v1.0.0..` is every later version, and `v1.0.0` is that one; without the first version a range starts at the earliest. `severity` is `critical`, `high`, `medium` or `low`. `url` may be left out. A field a compiler does not know is skipped.
- `limen audit [--ignore ID]...` checks every package the program gets from git, at the version it gets, whether limen.toml lists it or another package brings it. For each that has a known problem it prints the problems, worst first, who brings it, and the `limen update` command for the first later version in the index that has none of them. Its status is 1 when it finds any, and 0 when it finds none. `--ignore` leaves out a problem that does not matter to the program.
- A package is looked up by its repository and directory, however the URL is spelled. One that is not in the index is named, since nothing is known of it; it does not change the status. For one at a commit whose version the index does not have, or at a tag that is not a version, every problem of the package counts, and the output says that it may have them.
- An index that cannot be reached, or an advisory that cannot be read, is an error: `limen audit` never answers that there is no problem when it could not look.
- `limen add` warns on stderr when the version it adds, or a package that it brings, has a known problem. It still adds it. No other command looks for them, so a build needs no network for it.

## 19. Standard library

Written in Limen and built into the compiler; `use` any of them. They take capabilities only as parameters, like any other code. They use each other (`url` reads hex digits with `hex`), always the standard library's own modules, whatever modules the program has of the same names (section 18).

The standard library is checked like a dependency. `src/std/limen.toml` lists the capabilities each module may take, and every program that uses a module is checked against it (E0320), with or without a limen.toml of its own:

| Module | May take |
| --- | --- |
| `json`, `list`, `text`, `format`, `regex`, `errors`, `hex`, `base64`, `hash`, `csv`, `url`, `flags`, `compress`, `unicode`, `hpack`, `qpack`, `collections`, `toml`, `bigint`, `decimal`, `shape`, `prop`, `secret` | nothing: pure |
| `settings` | `env` and `fs`, for what it reads settings from |
| `arena` | nothing; trusted with the runtime's own helpers that open and close an arena, which change where values are kept and nothing a program can see |
| `mmio` | a device's registers, and `foreign` to write an address to one; trusted with the runtime's own helpers that read and write registers |
| `supervisor` | `clock`; trusted with the runtime's own helper that says where a caught panic happened |
| `actor` | `clock`; trusted with the same helper |
| `pubsub` | `rand`, for `link` alone (a name for this copy of the program) |
| `cache` | `clock`; trusted with the runtime's own helper that keeps a cleanup from being cut short by a cancellation |
| `http` | `net` (Net, Conn), `listen` (Listener, Conn), `clock` (time limits, rate limits) and `fs` (`files`); trusted with the runtime's own helper that writes a line to stderr, for a handler that panicked or a request body that is too large |
| `time` | `clock` and `fs`, for `within` and `load_zone` alone |
| `sql` | `fs` (the database file's directory); trusted with C (`[trust] foreign = ["sql"]`) to call SQLite |
| `log` | `stdout`, `stderr`, `clock` and `fs`: a Logger holds where it writes (`to_file` an `Fs`) and, for timestamps, a clock |
| `path` | `fs`, for `walk` alone |
| `uuid` | `rand` and `clock`, for `v4` and `v7` alone |
| `postgres` | `net` and `rand` (SCRAM's nonce) |
| `mysql` | `net` and `rand` (the padding of a password under the server's key) |
| `kube` | `net`, `listen` (`kube.fake` in tests, no other call), `fs` (the service account directory or the kubeconfig's), `env` (the API server's address), and `exec` and `clock` (a kubeconfig's exec plugin, and when its credential expires; `clock` and `rand` also for how long `keep_following` waits before it tries again, and `rand` for the WebSockets of `exec`, `start`, `connect` and `forward`); trusted with the runtime's own helpers that write a line to stderr and say where a caught panic happened, for a sync that panicked |
| `redis` | `net` |
| `nats` | `net`, `rand` (the subject answers come to, and how long it waits before it connects again) and `clock` (deadlines); trusted with the runtime's own helpers that put off a cancellation while tasks change what they share, and let another task go first |
| `kafka` | `net`, `clock` (timeouts, pauses and the time of messages) and `rand` (a login's nonce, and the partition it starts with); trusted with the runtime's own helpers, for a connection's state and CRC-32C |
| `stream` | `fs` |
| `websocket` | `net` and `rand` (a client's masking keys) |
| `http2` | `net`, `listen` (the server) and `clock` (`request_within`'s deadline and `Server`'s limits); trusted with the same stderr helper as `http` |
| `http3`, `quic` | `net`, `listen` (the server), `clock` (deadlines, and QUIC's own timers) and `rand` (connection ids); trusted with the runtime's own helpers that do QUIC's TLS handshake and packet encryption with OpenSSL, and with the stderr helper of `http` |
| `grpc` | `net`, `listen` (`serve_forever`) and `clock` (deadlines); trusted with the runtime's own helpers that list a name's addresses, within the `net` grant, and connect to one of them |
| `crypto` | `rand` (keys and nonces); trusted with the runtime's own helper, which calls OpenSSL as TLS does |
| `password` | `rand` (salts) |
| `session` | `rand` (ids) and `clock` (when they end) |
| `schedule` | `clock` (when jobs are due) |
| `idempotency` | `clock` (how long answers are kept, and how long a request may take) |
| `api` | `clock` (`once`, for `idempotency`) |
| `jwt` | `clock` (when tokens end) and `net` (`fetched` and `provider`, for a provider's keys); trusted with the same helper as `crypto` |
| `protobuf` | nothing: pure; trusted with the runtime's own helper for a `Float`'s bits |
| `metrics` | `clock`, for `instrument` alone, which times requests; trusted with the same helper for a `Float`'s bits, to keep one in an `Atomic`, and with the runtime's own numbers (tasks, memory, CPU time, descriptors) for `runtime` |
| `inspect` | `listen` (`serve`) and `clock`; trusted with the runtime's own helpers that count what the program itself does |
| `trace` | `clock` (a span's times), `rand` (its ids) and `net` (`otlp_http`, `otlp_grpc` and a span's `request`), and what a Logger holds (`stdout`, `stderr`, `fs`), for `span.logger`; nothing trusted |
| `otlp` | `net` (`over_http`, `over_grpc`), `clock` (the times of metrics and log records), and what a Logger holds (`stdout`, `stderr`, `fs`), for `logs.logger`; nothing trusted |
| `ui` | `ui`; trusted with C, the backend that comes with it for each platform (below) |

A module missing from the list may take nothing. `limen caps FILE --all` shows what each std function takes. What stays trusted, and why:

- The built-in methods of the capabilities themselves (`Net.get`, `Fs.read`, `Listen.on`, ...), written in C in the native runtime. They are where the grants are enforced (host allowlists, the fs root, read-only), so there is nothing below them to check them against; they are covered by the tests.
- The built-in methods of plain values (`Str`, `List`, `Map`, channels, ...). They take no capability, so they cannot do I/O.
- The std modules' source. It is embedded in the compiler, not fetched, so it is as trustworthy as the compiler binary; the manifest check makes sure that what it can do stays what it declares.
- The C libraries that std modules trusted in the manifest's `[trust]` declare in `foreign` blocks (SQLite for `sql`). Their calls need no `Foreign`, and the declarations are private to the module; the module wraps every call and keeps SQLite inside the `Fs` grant (see `sql` below). A standard library module that is not trusted cannot call C. Trusted modules may also declare the runtime's own helper library, `foreign "limen"`, which no other code may: `limen_copy(p, n)` copies C memory into `Bytes`, and a handle table (`limen_handle_new`, `_acquire`, `_release`, `_close`) keeps C pointers out of Limen values. `limen_eprint(s)` writes `s` and a newline to stderr, as `Stderr.print` does; Stderr is always granted, so it gives a module nothing a program lacks, and `http` uses it for what a server cannot return, a handler's panic. `limen_hold(1)` keeps a task that is being cancelled from stopping at a checkpoint, though not at a wait, until `limen_hold(-1)`: for changes to state that tasks share, which must not stop halfway. `limen_hash_blocks`, `limen_crc32` and `limen_crc32c` do the inner loops of SHA-256, SHA-1, CRC-32 and CRC-32C with the processor's own instructions, for `hash`, `compress` and `kafka`; where a processor has none they say so, and the module's own functions give the same answer. `limen_big_mul` and `limen_big_div` do the same for the products and quotients of `bigint`. A trusted module's values hold a random id from that table instead of a `Handle`, since any code can write `Handle { addr: ... }` but no code can turn an id into a pointer; an unknown or closed id is an error, and a pointer is freed only once no use of it is in progress.
- Callbacks. `http.serve(l, n, handler)` calls `handler` inside std code; the handler carries only the capabilities its closure captured from your code, which appear in your signatures, not std's.

### errors

Walking and printing the chain of causes of a `dyn Error` (section 4).

| Function | Result |
| --- | --- |
| `chain(e)` | `List[dyn Error]`: `e`, its cause, that one's cause, ... |
| `root(e)` | `dyn Error`: the innermost cause, the error that started it |
| `wrap(e, context)` | `dyn Error`: `e` with context, as `x? "context"` makes it |
| `own_message(e)` | `Str`: what this link adds, its message without its cause's message at the end |
| `report(e)` | `Str`: the chain, one link per line, each after the first marked `caused by:` |

```
use errors

match start(root.fs) {
    Ok(s) => run(s),
    Err(e) => root.stdout.print(errors.report(e)),
}
// starting
// caused by: reading config
// caused by: denied: fs: not granted (run with --grant fs=DIR)
```

### json

| Item | Meaning |
| --- | --- |
| `enum Value { Null, Bool(Bool), Num(Float), Int(Int), Str(Str), Arr(List[Value]), Obj(List[Field]) }` | a JSON value; objects keep their fields in order. A number written as a whole number that fits an `Int` (no `.` or exponent, not `-0`) parses as `Int`, exactly, so ids and counts above 2^53 survive a round trip; any other number is a `Num`. A whole-number `Num` prints as digits (`1000.0` as `1000`) and so reads back as an `Int` of the same value |
| `struct Field { key: Str, value: Value }`, `field(key, value)` | an object member |
| `parse(s) -> Result[Value, Str]` | the error names what was expected and the byte offset. Numbers follow RFC 8259 exactly (`01`, `1.`, `.5` and `+1` are errors); one beyond `Float`'s range (`1e999`) is an error, one too small to tell from zero reads as `0`. Where RFC 8259 leaves the choice to the parser, `parse` refuses: half a surrogate pair, `"\ud800"` alone, which no `Str` can hold ("lone surrogate \ud800 at byte 1"); an object that repeats a key, which parsers disagree on and I-JSON (RFC 7493) forbids ("duplicate key `id` at byte 8"); more than 512 arrays and objects inside each other ("nested deeper than 512 at byte 512"); and a number longer than 400 characters ("number longer than 400 characters at byte 0"). It reads nesting with a list rather than recursion, so even the deepest document it accepts fits a task's stack. `decode` reads through `parse`, so the same text is refused there |
| `stringify(v) -> Str` | compact JSON; integral numbers print without `.0`, others in the fewest digits (17 at most) that read back as the same `Float`; NaN and the infinities, which JSON cannot write, print as `null`. An `Obj` is written as it is, so one built with a key twice gives text that `parse` refuses; `encode` never does that, since a struct's fields and a map's keys are distinct. Like `parse`, it tracks the open arrays and objects in a list, so a `Value` of any depth fits a task's stack |
| `quote(s) -> Str` | a JSON string literal |
| `v.get(key)`, `v.at(i)` | methods: `Option[Value]`, an object member or an array item |
| `v.as_str()`, `as_num()`, `as_int()`, `as_bool()`, `as_list()` | methods: `Option` of the payload, `None` for another kind; `as_num` reads an `Int` too, and `as_int` a `Num` that is a whole number |
| `encode(x) -> Str` | the JSON text for any value whose type is made of `Int`, the fixed-size integers (below), `Float`, `Float32` (below), `Str`, `Bool`, `Value`, `Option`, `List`, `Map` with `Str` keys, tuples, `Simd` (below), and structs and enums of those. A struct is an object with its fields in declared order, each under its key: its name, or its `@key` (`resource_version: Str @key("resourceVersion")`, section 4), and a field that is `None` is left out, so an object carries only the fields that are set (`Some(None)` in an `Option[Option[T]]` field writes the key with `null`); `None` anywhere else (a list item, a map value, a tuple item, an enum payload, the whole value) is `null`; a tuple is an array; an enum's unit variant is its name as a string, `"Point"`, and a variant with a payload an object with one member, `{"Circle": 1.5}`, or for several items `{"Rect": [2, 3]}`. A variant's `@key` stands in place of its name, and an enum with `@tagged` has a form of its own (below) |
| `decode(s) -> Result[T, Str]` | reads such a value back: `let t: Todo = json.decode(body)?`. Each field reads the member of its key, its name or its `@key`. Members the struct does not have are ignored; a missing one reads as `null`, so an `Option` field may be left out and any other is an error. In an `Option[Option[T]]` field a missing member is `None` and a `null` one `Some(None)`, as `encode` writes them. The error says where: "`todos[2].title`: expected a string, found a number", "`id` is missing" |
| `to_value(x) -> Value` | `encode` without the text: the `Value` that `encode` would write, field keys and left-out `None` fields included, for an API that takes a `Value` (`k.apply(path, manager, json.to_value(d))` with the `kube` module). For a type that holds itself the compiler writes the text and parses it back, so it works at any depth |
| `from_value(v) -> Result[T, Str]` | `decode` without the text: reads a `Value` by the same rules, `let d: k8s.Deployment = json.from_value(v)?`, with the same errors |

The compiler writes the conversions for each type `encode`, `decode`, `to_value` and `from_value` are used with, as ordinary functions, so the type must be known where they are used: `let r = json.decode(s)` alone, or `json.encode(x)` inside a generic function where `x` has a type parameter's type, is E0212. So is a type with no JSON form, one holding a capability, a function, a channel, `Bytes`, an array or a `dyn` value, with the message saying which part. For a type that holds itself (a `Node` whose `next` is an `Option[Node]`, an enum list, a tree), they keep their place in a list rather than recursing once per level: `encode` writes such a value however deep it is, and `decode`, which reads at most 512 levels (`parse`), takes the same small stack at any depth, so both work inside a task.

**Tagged enums.** Most public APIs write a choice as one object with a member that says which it is. `@tagged` on an enum gives it that form, and names the member:

```
struct Move {
    x: Int,
    y: Int,
}

struct Said {
    text: Str,
}

@tagged("type")
enum Event {
    Moved(Move) @key("moved"),
    Said(Said) @key("said"),
    Closed @key("closed"),
}
```

`json.encode(Moved(Move { x: 1, y: 2 }))` is `{"type":"moved","x":1,"y":2}`, and `Closed` is `{"type":"closed"}`. The member comes first, and its value is the variant's `@key`, or else its name.

- A variant holds nothing or one struct, whose fields stand beside the member. Anything else (a number, a list, two values, another enum, a type parameter, a struct with an `@encode` of its own) is E0126 at the variant: put it in a struct, whose field then has a name. A field whose key is the member's is E0124.
- Decoding finds the member wherever it is in the object, and ignores members that the struct does not have, as for any struct. It is an error when the member is missing ("`type` is missing") or names no variant, and the form without `@tagged`, `{"Moved": {"x": 1}}`, is not read. An object whose member comes first, or after plain values only, is read fastest.
- The attribute changes json, yaml and toml, and what is made from an enum's shape: `api` and its TypeScript, where `switch (e.type)` narrows to the variant's fields. Protobuf, `@export` and printing stay as they are.
- Adding `@tagged` to an enum, or a `@key` to one of its variants, changes what is written and read: what was stored before reads as an error.

**Fixed-size integers.** `Int8` to `Int32` and `UInt8` to `UInt64` are JSON numbers. Decoding refuses a number outside the type's range, or one that is not whole, saying where: "`a`: expected a whole number from -128 to 127, found 128". A `UInt64` past the largest `Int` is written as the nearest `Float`, as JSON has no larger integer to give, and read back from a whole number up to 2^64 (18446744073709551616 reads as the largest `UInt64`), so above 2^63 it keeps only the 53 bits a `Float` holds.

**Float32 and Simd.** A `Float32` is a JSON number: its 6-digit text when that reads back as the same `Float32` (`0.1` is `0.1`), else the `Float` it is exactly (`1.0 / 3.0` as a `Float32` is `0.3333333432674408`), so decoding always gives back the same `Float32`. Decoding reads any number and rounds it to the nearest `Float32`, and refuses a finite number past the largest one, "`gain`: expected a number within Float32's range, found 1e+300". A `Simd[T, N]` is an array of its `N` lanes, each as its lane type is written; decoding needs exactly `N` items, "`pos`: expected an array of 4 items, found an array", and checks each lane as it would a `T` ("`raw[0][3]`: expected a whole number from 0 to 255, found 256"). Its number of lanes must be known where it is converted, as any type must; a `Simd` whose `N` is a type parameter has no form until the type is.

**A type through its representation.** A type whose encoded form is not its shape names a representation, a type the format already converts, with two functions: `@encode` converts the value to it, and `@decode` back. The conversions then treat the type as a leaf that goes through them.

```
pub enum IntOrString {
    Int(Int),
    Str(Str),
}

@encode
pub fn int_or_string_value(x: IntOrString) -> json.Value {
    match x {
        Int(n) => json.Int(n),
        Str(s) => json.Str(s),
    }
}

@decode
pub fn int_or_string_from(v: json.Value) -> Result[IntOrString, Str] {
    match v {
        json.Int(n) => Ok(Int(n)),
        json.Str(s) => Ok(Str(s)),
        _ => Err("expected an integer or a string"),
    }
}
```

- `@encode` goes on a function `fn(T) -> R` and `@decode` on a function `fn(R) -> Result[T, Str]`, each with one parameter that is not `mut`. `T` is a struct or enum declared in the same module as the function, and `R` is another type (E0129 otherwise). A type has at most one of each, and when it has both, the one gives the `R` the other takes (E0129).
- A `T` with type parameters is converted for all of its arguments: the function has the same type parameters, in any order and by any names, without bounds (`@encode fn items[T](x: Box[T]) -> List[T]`, `@decode fn boxed[A](v: List[A]) -> Result[Box[A], Str]`), and `R` may use them or not. A function for one instance (`x: Box[Int]`), a type parameter `T` does not have and a bound are E0129. The representation may hold its type again only through an argument: with `kids: Box[Tree]` a `Tree` converts as any type that holds itself, `decode` reading it a step at a time. In protobuf a field that always holds its own message that way (`w: Wrap[M]`, represented as `M`) is E0212, since such a message has no end.
- `R` is any type the format converts: `Int`, `Str`, `Bytes`, `json.Value`, a struct, a list, or another type with its own `@encode` (a chain). One pair serves every format whose values include `R`: a `Str` works in json, yaml, toml and sql, a `json.Value` in json and yaml (yaml converts a `json.Value` as the YAML of the same shape), and an `R` a format has no form for is E0212 where it is used ("it holds `Bytes` through the representation of `B`, which has no JSON form"). An `R` that holds `T` again, directly or through other types (`@encode fn f(x: Tree) -> List[Tree]`), is E0129: the conversion would never end.
- Encoding needs only `@encode`, decoding only `@decode`. Converting a type the other way is E0212, naming it and the attribute to add: "`json.decode` cannot convert `Id`: it has no `@decode` function", with the note "add a `@decode` function beside `Id`: `fn(Str) -> Result[Id, Str]`".
- The decode error is the function's `Str`, at the place where it happened as for any decode error: "`spec.ports[0].targetPort`: expected an integer or a string". A field of such a type that is missing reads as the representation of `null`, so its `@decode` decides, and an error there is "`targetPort` is missing".
- The functions are ordinary ones: called by name, checked as usual. The conversions are written in the format's module and call them as any module would, so in a module they are `pub` (E0402 at the attribute otherwise).

### yaml

YAML 1.2 with the core schema only: no YAML 1.1 booleans (`yes`, `on`), sexagesimal numbers or `<<` merge keys. Written in Limen, so it is the same in both backends and the playground.

| Item | Meaning |
| --- | --- |
| `enum Node { Null, Bool(Bool), Int(Int), Float(Float), Str(Str), Seq(List[Node]), Map(List[Pair]), Tagged(Str, Node) }`, `struct Pair { key: Node, value: Node }` | a node. A mapping keeps its pairs in source order, and a key may be any node. `Tagged` holds a node whose tag the core schema does not resolve, with the tag in full (`!custom`, `tag:example.com,2000:app/foo` through a `%TAG` handle, `tag:yaml.org,2002:binary` for `!!binary`) and the node underneath, a `Str` for a scalar |
| `parse(s) -> Result[Node, Str]` | the one document of a stream; `Null` for a stream with none (`""`, only comments). A second document is an error: "line 5, column 1: a second document; parse reads one, parse_all reads a stream of several" |
| `parse_all(s) -> Result[List[Node], Str]` | every document of a stream (`---` and `...`), in order |
| `stringify(n) -> Str` | block style, as below; the text ends with a newline and `parse` reads it back as `n` when `n` is a node `parse` can make. A `Tagged` node it never makes is written as near as YAML can say it: one holding a null, bool or number as the tag and that scalar's text (`!t 3`), which reads back as the tag and a `Str`, and one holding another `Tagged` with the outer tag alone |
| `n.get(key)`, `n.at(i)` | methods: `Option[Node]`, the value of the key that is the string `key` in a mapping, or a sequence's item |
| `n.as_str()`, `as_int()`, `as_float()`, `as_bool()`, `as_seq()`, `pairs()` | methods: `Option` of the payload, `None` for another kind; `as_int` reads a whole-number `Float` too, `as_float` an `Int`; `as_seq` gives `List[Node]`, `pairs` a mapping's `List[Pair]` |
| `to_json(n) -> Result[json.Value, Str]` | a sequence is an array, a mapping an object, a `Float` a `Num` (an infinity or NaN stays a `Num`, which `json.stringify` writes as `null`). A mapping with a key that is not a string has no JSON form, `Err("a map key that is not a string has no JSON form")`, and nor does a `Tagged` node, `Err("a tagged node has no JSON form")` |
| `from_json(v) -> Node` | an array is a `Seq`, an object a `Map` with `Str` keys, a `Num` a `Float` |
| `max_depth()`, `max_alias_nodes()`, `max_alias_depth()` | the limits below: `512`, `1000000` and `100` |

**Scalars.** A plain scalar with no tag resolves by the core schema's table; anything else is a `Str`:

- `null`, `Null`, `NULL`, `~` and an empty node are `Null`.
- `true`, `True`, `TRUE`, `false`, `False` and `FALSE` are `Bool`.
- `[-+]?[0-9]+`, `0o[0-7]+` and `0x[0-9a-fA-F]+` are `Int` (`0o17` is 15, `-0` is 0). An integer outside `Int`'s range is an error, "line 1, column 1: the integer 9223372036854775808 does not fit in an Int".
- `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?` (`1.5`, `.5`, `1.`, `1e3`) is a `Float`, and so are `.inf`, `.Inf` and `.INF` with an optional sign, and `.nan`, `.NaN` and `.NAN`.
- Anything else, `yes`, `0b1`, `1_000` and `2024-01-01` included, is a `Str`.

A quoted or block scalar is always a `Str`. The tags `!` and `!!str` make any scalar a `Str`, and `!!null`, `!!bool`, `!!int` and `!!float` resolve the text as that type (quoted or not, `!!float` taking integers too); text that does not match is an error, "line 1, column 1: `x` does not match its tag !!int". `!!seq` and `!!map` are only for their own kind of collection, and a collection cannot have a scalar tag ("a sequence cannot have the tag !!str"). Any other tag, `!!set` and `!!omap` included, gives `Tagged`.

**Writing.** `stringify` writes block style with a two-space indent: `key: value` for a mapping, `- ` for each item of a sequence (a mapping or sequence in an item starts on the item's line), `[]` and `{}` for empty ones, and a tag before its node (`!!set`, `!local`, or `!<...>` for any other). A key that is a collection, a tagged node or a string over 1000 bytes is written with `? `. Every node reads back as itself, with no anchors written: `parse(stringify(n))` is `n` for any `n` that `parse` can make. A `Float` keeps its kind (`1.0`, `.inf`, `-.inf`, `.nan`). A string is written plain only when that reads back as the same `Str` and plain style allows it: not empty, no space at either end, no leading `-?:,[]{}#&*!|>'"%@` or backtick, no `: ` or ` #` inside, no `:` last, no control characters, and not starting `---` or `...`. YAML 1.1 readers take more words for something else, so `no`, `yes`, `on`, `off`, `y`, `n`, `<<`, and text made of the characters of numbers and dates that starts with a digit (`0b1`, `1_000`, `1:30`, `2024-01-01`) are quoted too. A quoted string is double-quoted with `json.quote`'s escapes, and `\u` for DEL, C1 controls, U+2028, U+2029, U+FEFF, U+FFFE and U+FFFF. A string of several lines is a `|` block scalar (`|-` with no final newline, `|` with one, `|+` with more), unless a line ends in a space, it holds a tab or another control character, or its first line that is not empty starts with a space; then it is double-quoted. Like `parse`, it keeps its place in a list rather than recursing.

**Anchors and aliases.** An alias is the node its anchor names, so `b: *x` after `a: &x [1, 2]` makes `b` the same `[1, 2]`. Anchors belong to their document, and a later anchor of the same name replaces an earlier one. An alias with no anchor before it is an error, and so is one inside the node it names (`&a [*a]`), which would be a cycle.

**Keys.** A key that repeats in one mapping is an error, "line 2, column 1: duplicate key `a`". Keys are compared as nodes: `1` and `0x1`, and `a` and `'a'`, are the same key, and so is a key that comes through an alias, or a collection key written twice. A mapping's pairs are compared in order, so `{a: 1, b: 2}` and `{b: 2, a: 1}` count as different keys. `1` and `1.0` (an `Int` and a `Float`) are different keys. Each node in a key is looked at once, as it is read, however deep keys sit inside other keys, so checking keys costs what reading them does.

**Converting values.** `encode(x) -> Str` is the YAML text for `x`, written by `stringify`, and `decode(s) -> Result[T, Str]` reads one back: `let c: Config = yaml.decode(text)?`. They take the types `json.encode` and `json.decode` take, with `yaml.Node` in place of `json.Value`; a `json.Value` inside such a type is the YAML of the same shape, written with `from_json` and read with `to_json` ("`extra`: a tagged node has no JSON form"), while `json.encode` and `json.decode` refuse a `yaml.Node` with E0212 ("it holds `yaml.Node`, which has no JSON form"; convert it with `yaml.to_json` first). The compiler writes the conversion for each type as it does for `json`, with the same E0212 when the type is not known where they are used or holds something with no YAML form ("`yaml.encode` cannot convert `H`: it holds `Fs`, which has no YAML form"). Values are written as `json` writes them: a struct is a mapping with a string key per field, in declaration order, the field's name or its `@key` (`current_context: Str @key("current-context")` reads and writes a kubeconfig's `current-context`); an enum value is its variant's name (`Point`) or a mapping of the name to the payload (`Circle: 1.5`, `Rect: [2.0, 3.0]`), a variant's `@key` in place of its name, and one of an enum with `@tagged("type")` is a mapping with `type: moved` first and the variant's fields after it; a tuple is a sequence; a struct field that is `None` is left out and `None` elsewhere is `null`; a `Map[Str, V]` is a mapping. `decode` parses with `parse`, so a syntax error keeps its "line L, column C: " start, then reads by the same rules as `json.decode`: keys the struct does not have are ignored, a missing key reads as `null` so an `Option` field may be left out, an `Int` field takes a whole-number `Float` and a `Float` field an `Int`, a `Map[Str, V]` needs string keys, and a `Tagged` node is read only into a `yaml.Node`. A node of the wrong kind is named by where it is, in YAML's words: "`todos[2].title`: expected a string, found an integer", "`id` is missing", "`counts`: expected a string key, found an integer". A type with `@encode` and `@decode` converts through its representation as for `json` (section 19, json). A type that holds itself is encoded and decoded without recursing per level, as for `json`: `encode` writes such a value however deep it is, but `decode` reads at most `max_depth()` sequences and mappings inside each other, as `parse` does, so a value deeper than that (a tree of about 256 levels, each a mapping and the list in it) is written but not read back. Block style indents every level, so such text also grows with the depth as well as the size.

**Limits.** These make untrusted input safe, however it is written:

- Nesting: at most `max_depth()`, 512, sequences and mappings inside each other ("nested deeper than 512"). The levels of the node an alias names count where the alias stands.
- Alias expansion: the nodes that the aliases of one stream stand for count towards `max_alias_nodes()`, 1,000,000 ("these aliases expand past the limit of 1000000 nodes"). Each anchor records how many nodes its node is, so an alias is charged before it is used, and a stream of aliases of aliases (billion laughs) fails at once, without expanding.
- Aliases inside aliases: at most `max_alias_depth()`, 100 ("aliases nested more than 100 deep").

The parser, the composer, `to_json` and `from_json` keep their place in lists rather than recursing, so a document at the deepest nesting allowed fits a task's stack. An alias shares the node its anchor names rather than copying it. Every error starts with the line and column where it is found, both counted from 1: "line 4, column 3: ...".

### toml

TOML 1.0, all of it, checked against the toml-test suite's cases. Written in Limen, so it is the same in both backends and the playground.

| Item | Meaning |
| --- | --- |
| `enum Value { Str(Str), Int(Int), Float(Float), Bool(Bool), Datetime(Datetime), Array(List[Value]), Table(List[Pair]) }`, `struct Pair { key: Str, value: Value }` | a value. A `Table` keeps its pairs in source order. TOML has no null |
| `struct Date { year, month, day }`, `struct Time { hour, minute, second, nanos }`, `struct Datetime { date: Option[Date], time: Option[Time], offset: Option[Int] }` | TOML's four kinds of date-time, by which parts are there: an offset date-time has all three (`offset` in minutes east of UTC, `Z` being 0 and `-07:00` -420), a local date-time no `offset`, a local date only `date`, a local time only `time`. `nanos` is the fraction of the second; digits past the ninth are dropped. All fields are `Int` |
| `parse(s) -> Result[Value, Str]` | the document as a `Table`. The text must be UTF-8; a byte-order mark at the start is skipped |
| `stringify(v) -> Result[Str, Str]` | the document for a `Table`, as below; any other value is no document, `Err("a TOML document is a table, not an integer")` |
| `quote(s) -> Str` | a TOML basic string, with quotes and escapes |
| `datetime_text(d) -> Str` | the date-time as TOML and RFC 3339 write it: `1979-05-27T07:32:00Z`, `1979-05-27T00:32:00.5-07:00`, `1979-05-27`, `07:32:00`; the fraction keeps the digits it needs |
| `d.epoch_ms() -> Option[Int[ms]]` | an offset date-time as epoch milliseconds, the number `Clock.now_ms()` gives and the `time` module takes; `None` for the local kinds, which name no one moment |
| `v.get(key)`, `v.at(i)` | methods: `Option[Value]`, a table's value for `key` or an array's item |
| `v.as_str()`, `as_int()`, `as_float()`, `as_bool()`, `as_datetime()`, `as_array()`, `pairs()` | methods: `Option` of the payload, `None` for another kind; `as_int` reads a whole-number `Float` too, `as_float` an `Int` |
| `max_depth()` | `512`, the limit below |

**Reading.** `parse` refuses everything TOML 1.0 refuses, each error starting with the line and column where it is found, both counted from 1:

- A key defined twice, in any of TOML's ways: "line 3, column 1: the table `a` is defined twice", "line 2, column 1: `a` is a value already, not a table", "line 2, column 1: `a` is defined already, and not as an array of tables". A dotted key cannot add to a table that a `[header]` or an inline table made, nor a header to an inline table.
- Numbers: no leading zero (`01`), `_` only between digits, no sign on `0x`, `0o` and `0b`, a digit on both sides of `.`. An integer outside `Int`'s range is an error, "line 1, column 5: the integer 9223372036854775808 does not fit in an Int". `inf`, `nan` and their signed forms are `Float`s.
- Strings: only TOML's escapes ("`\q` is not an escape TOML has"), `\u` and `\U` only for Unicode scalar values, no control characters but tab, and no line break in a single-line string.
- Date-times: each part in range, the day for its month and year ("the day 29 is out of range for 2023-02"), seconds required, and an offset from -23:59 to +23:59. A space may stand for the `T`.

**Writing.** `stringify` writes a table's own keys first, then a `[table]` for each table in it and a `[[table]]` for each item of an array of tables, in order, at every depth. An array that holds anything but tables, and a table inside such an array, are written inline (`[1, 2]`, `{ x = 1 }`). A key is bare when it can be, quoted otherwise. Strings are basic strings with `quote`'s escapes; floats keep a `.0` or an exponent (`inf`, `-inf`, `nan`, `-0.0`); date-times are written by `datetime_text`. What `parse` makes reads back with the same keys and values, a table's own keys moved before its tables.

**Converting values.** `encode(x) -> Result[Str, Str]` is the TOML document for `x`, written by `stringify`, and `decode(s) -> Result[T, Str]` reads one back: `let c: Config = toml.decode(text)?`. They take the types `json.encode` and `json.decode` take, with `toml.Value` in place of `json.Value`, and write them as `json` does: a struct is a table with a key per field, the field's name or its `@key`, in declaration order; an enum value is its variant's name or `@key`, or a table of it to the payload, and one of an enum with `@tagged("type")` a table with `type = "moved"` and the variant's fields; a tuple is an array; a `Map[Str, V]` is a table. `encode` gives a `Result` because not every value is a TOML document: TOML has no null, so a `None` field or map value is left out and a `None` anywhere else is an error ("`xs[1]`: TOML has no null, so a `None` can only be left out, as a field or map value"), and the value at the top must be a table ("a TOML document is a table, not an integer"). `decode` parses with `parse`, so a syntax error keeps its "line L, column C: " start, then reads by the rules of `json.decode`: keys the struct does not have are ignored, a missing key reads as no value, so an `Option` field may be left out and any other is an error ("`id` is missing"); with no null, an `Option[Option[T]]` field is never `Some(None)`, which `encode` leaves out as it does `None`; an `Int` field takes a whole-number `Float` and a `Float` field an `Int`; a `Str` field takes a date-time as its `datetime_text`. A value of the wrong kind is named by where it is: "`todos[2].title`: expected a string, found an integer". The fixed-size integers are range-checked as in `json` ("`port`: expected a whole number from 0 to 65535, found 65536"), and a type with `@encode` and `@decode` converts through its representation (section 19, json); a `json.Value` or `yaml.Node` representation, or any `json.Value` or `yaml.Node` inside the type, has no TOML form, and `json` and `yaml` refuse `toml.Value` alike (E0212: "it holds `toml.Value`, which has no JSON form"). A type that holds itself is converted without recursing per level, as for `json`, `decode` reading at most `max_depth()` levels.

**Limits.** Arrays and inline tables may be open inside each other at most `max_depth()`, 512, deep ("nested deeper than 512"). The parser, `stringify` and the conversions keep their place in lists rather than recursing, so any document fits a task's stack.

### protobuf

Protocol Buffers' binary wire format (proto3), as gRPC, etcd and many cloud APIs send it. A message is a struct whose fields each have a number, `@field(n)` (section 4, Attributes); there is no `.proto` compiler, so the types are written by hand, numbers and all.

```
use protobuf

pub struct Ping {
    pub id: Int @field(1),
    pub note: Option[Str] @field(2),
    pub tags: List[Str] @field(3),
}

let b: Bytes = protobuf.encode(ping)
let p: Ping = protobuf.decode(b)?
```

| Function | Result |
| --- | --- |
| `encode(x) -> Bytes` | the message `x` in the wire format |
| `decode(b) -> Result[T, Str]` | a message read back: `let p: Ping = protobuf.decode(b)?` |
| `of() -> Of[T]` | the message type expected there, as a value (below) |
| `max_depth() -> Int` | 100: how deep messages may be inside each other when decoding |

The compiler writes the conversions for each type they are used with, as for `json`, so the type must be known where they are used (E0212 otherwise). `T` is a struct with `@field` on every field (E0212 naming the first without one, "`protobuf.encode` cannot convert `A`: field `b` of `A` has no `@field` number"), made of these:

| Limen | proto | wire |
| --- | --- | --- |
| `Int` | `int64` | varint; a negative one is ten bytes |
| `Int32` | `int32` | varint; a negative one is ten bytes, and decoding keeps the low 32 bits |
| `Int8`, `Int16` | `int32` | the same; decoding refuses a value outside the type's range ("`b`: expected an int32 from -128 to 127, found 200") |
| `UInt32`, `UInt64` | `uint32`, `uint64` | varint; decoding a `uint32` keeps the low 32 bits |
| `UInt8`, `UInt16` | `uint32` | the same; decoding refuses a value outside the type's range |
| `Bool` | `bool` | varint |
| `Float` | `double` | fixed64, little-endian |
| `Str` | `string` | length-delimited, UTF-8 checked when decoding |
| `Bytes` | `bytes` | length-delimited |
| a struct with `@field` on every field | a message | length-delimited |
| an enum whose variants have no payload | an enum | varint: the variant's `@field` number, or its index |
| `List[T]` | `repeated T` | packed for numbers, bools and enums; one field per item otherwise |
| `Map[K, V]`, `K` `Str` or an integer type | `map<K, V>` | one entry per key, a message with the key as field 1 and the value as field 2 |
| `Option[T]` | `optional T` | there or not |

`T` in `List`, `Map` and `Option` is a scalar, a message or an enum: a list of lists, an `Option` of a list, a map with other keys, a tuple, an enum with a payload or anything else is E0212 ("it holds `List[Int]`, which has no protobuf form"; "variant `Circle` of `Shape` has a payload"). A type that holds itself through an `Option` or a `List` works. A type with `@encode` and `@decode` converts through its representation as for `json` (section 19, json): the field is written as its representation, with its wire type (a type represented as `Str` is length-delimited, one represented as `Int` a varint, packed in a list), a representation that is a message makes the type a message too, and a representation protobuf has no form for is E0212 ("it holds `B`, represented as `List[Int]`, which has no protobuf form"). A field left out of a message decodes as its representation's zero value, which `@decode` then gets, so a `@decode` that refuses it makes the field required; write `Option[T]` for a field that may be absent.

- **Encoding** writes the fields in order of their numbers, whatever order they are declared in. A field that is not an `Option`, a list or a map and holds its zero value (`0`, `false`, `""`, empty `Bytes`, `0.0`, the variant numbered 0) is left out, as proto3 does; `-0.0` is written. A message field is always written, an `Option` field whenever it is `Some`, even `Some(0)`, and a list or map field once per item or entry (none when empty). So the bytes match what protobuf's own libraries write for the same `.proto`, map entries aside, which come in the map's order.
- **Decoding** reads fields in any order and skips those the struct does not have, of every wire type (varint, fixed64, length-delimited, fixed32, and the groups proto2 had). A field that is not there reads as its zero value, a message as one whose fields are all their zero values, and an `Option` as `None`; a field given more than once reads as the last, a message too (protobuf would merge them). A repeated number is read packed or not, or both. A map entry may leave out its key or value (their zero values); a key given twice keeps the last value.
- **Errors** say where: "`ports[1].name`: expected length-delimited bytes, found a varint", "`phase`: `Phase` has no variant numbered 9", "`labels[0]`: truncated: field 2 runs past the end", "`name`: a string is not UTF-8 at byte 3", "field number 0 is out of range", "field 5 has wire type 7, which protobuf does not have". Messages nested more than `max_depth()` deep are an error rather than a deep stack. `encode` recurses once per level, so a value nested thousands deep needs a deep stack to write.
- **Kinds.** `@field(n, kind)` writes a number another way: `sint` is `sint64` for `Int` and `sint32` for `Int32` (zigzag varints), `fixed` is `fixed32` for `UInt32` and `fixed64` for `UInt64`, `sfixed` is `sfixed64` for `Int` and `sfixed32` for `Int32`, and `float` is a 32-bit `float` for `Float`, rounded to the nearest. In an `Option`, a `List` or a `Map` it says how the item or value is written. Any other type with a kind is E0212 ("field `a` of `A` is `Str`, which protobuf does not write as `sint`").
- **`oneof`** is an `Option` of an enum whose variants each carry one value and have a `@field` number, on a struct field without `@field`: `contact: Option[Contact]` with `enum Contact { Email(Str) @field(5), Phone(Int) @field(2, sint) }`. A value is a scalar, a message or an enum without payloads. The variants' numbers are the message's own, so none may be a field's or another variant's (E0212). The set variant is written even when it holds its zero value, and `None` writes nothing. When more than one comes, the last one wins.
- **Types as values.** `encode` and `decode` need the type where they are written, so a library cannot use them for a type of its caller's. It takes a `protobuf.Of[T]` instead: `pub fn publish[T](q: Queue, msg: T, of: protobuf.Of[T])`, called as `publish(q, msg, protobuf.of())`, where the compiler puts in the type expected there (E0212 where it is not known). `(of.to)(x)` is `encode` and `(of.from)(b)` is `decode`. `of.name` and `of.types` say what the type is made of: every message and enum it reaches, itself first, a `Type.Message(name, fields)` or a `Type.Enum(name, variants)`. A `Field` has its `name`, its `number`, its `label` (`One`, `Optional`, `Repeated`, `MapOf(key)` or `OneOf(name)`), its `kind`, protobuf's word for it (`int64`, `string`, `message`, `enum`), and `of`, the name of its message or enum. Names are without their module; two types of one name are `Item` and `Item2`, and `Page[Item]` is `Page_Item`.
- Not yet: unknown fields kept for writing back; proto2's groups and defaults. They come when a real `.proto` needs them.

### http

HTTP/1.1, plain or over TLS. The server keeps connections alive between requests and reads pipelined requests in order; bodies can be streamed in pieces both ways. The client uses TLS for `https://` URLs; the server uses TLS when its listener came from `Listen.on_tls`, and nothing else changes.

| Item | Meaning |
| --- | --- |
| `struct Header { name, value }`, `req.header(name)`, `resp.header(name)`, `find_header(headers, name)` | headers; lookup ignores case |
| `struct Request { method, path, version, headers, body, client, .. }`, `new_request(method, path, headers = [], body = "", client = "")` | `version` is `"HTTP/1.1"` or `"HTTP/1.0"`. `client` is the address and port it came from (`"10.0.0.7:51514"`). It may gain fields, so `new_request` makes one to call a handler with, in a test say |
| `struct Response { status: Int, headers, body, .. }`, `respond(status, headers, body)`, `text(status, body)`, `json(status, body)`, `html(status, body)`, `reason(status)` | a response; `text`, `json` and `html` set its Content-Type |
| `get(net, url)`, `post(net, url, content_type, body)`, `request(net, method, url, headers = [], body = "")` | `Result[Response, IoError]`; `http://` and `https://` URLs, read with the `url` module: the request names the path and query (`/` when there is no path), never the `#fragment`, which stays with the client; an IPv6 host is written in brackets (`http://[::1]:8080/`); a URL `url.parse` rejects is an error with its message. Chunked responses decoded, one connection per request. Unless `headers` has an Accept-Encoding, the request says `Accept-Encoding: gzip`, and a body sent with `Content-Encoding: gzip`, `deflate` or `zstd` is decompressed with the `compress` module (up to 64 MiB; damaged data is an error), the response then leaving out Content-Encoding and Content-Length, which describe the bytes sent |
| `client(net) -> Client`, `c.request(method, url, headers = [], body = "")`, `c.get(url)`, `c.post(url, content_type, body)` | the same requests, from a client that keeps its connections open for the next request to the same server, which then waits for no TCP or TLS handshake. Copies of a `Client` share the connections (at most 16 idle ones are kept), and tasks may use it at once: each connection carries one request at a time. A connection the server closed in the meantime is replaced. When it closes one just as a request leaves, the request is sent again on a new connection, except a POST or a PATCH, which the server may have acted on: that is `Err(Failed("http: connection closed before the response"))` |
| `c.guarded(guard) -> Client`, `guard(clock) -> Guard`, `struct Guard { try_ms, all_ms, tries, wait_ms, max_wait_ms, fails, of, open_ms, report }` | the client, with time limits, asking a server that fails again after a wait, and leaving one alone that keeps failing (below) |
| `request_fold(net, method, url, headers, body, init, f)` | `Result[(Response, T), IoError]`: the body is passed to `f: fn(T, Str) -> T` piece by piece as it arrives instead of being held in memory, as it was sent (not decompressed: it asks for no encoding unless `headers` does); the response comes back with an empty body |
| `request_lines(net, method, url, headers, body, f)` | `Result[Response, IoError]`: for a stream that may never end (a Kubernetes watch, server-sent events, a log follow), each line of a 2xx body is passed to `f: fn(Str) -> Bool` as soon as it has arrived, without its `\n` or `\r\n`; `f` returns `false` to stop, and the connection is closed. Any other status is returned with its whole body, and `f` is not called |
| `serve_forever(listener, handler) -> IoError` | serve every connection in its own task until the listener is closed (by another task holding it) or fails; returns that error. The tasks are an `interleaved` group (section 10): what a handler prints goes out at once |
| `route(request, routes) -> Response` | answer with the first `Route` whose pattern matches the method and path, calling its handler; 404 when no path matches, 405 with an `Allow` header when a path matches but no method does (below) |
| `error_page(status, detail) -> Response`, `accepts_html(request) -> Bool` | an HTML page for an error status in the design of limen-lang.org, light or dark as the visitor's system is, with nothing fetched; `detail` is escaped. `accepts_html` is true when the Accept header names `text/html`. `route`'s 404 and 405 and the server's 500 for a handler that panics are this page when the request accepts HTML, and plain text (`not found`, `method not allowed`, `internal error`) otherwise; those for a request that could not be read (400, 408, 413, 414, 431) are always plain text |
| `r.query() -> Params`, `r.form() -> Params` | the fields of the address's query string, and of a form sent as the body: `application/x-www-form-urlencoded`, or `multipart/form-data`, which has files too (below). There are none for another Content-Type. They are read as browsers write them: `+` is a space, and a `%` that starts no escape stays as it is, so reading never fails |
| `form.file(name) -> Option[Upload]`, `form.files(name) -> List[Upload]`, `struct Upload { name, content_type, body }` | the first file, or every file, sent in the form's field `name` (below) |
| `form.problem() -> Option[Str]` | why a `multipart/form-data` body could not be read; the form is then empty |
| `multipart(fields: List[(Str, Str)], files: List[(Str, Upload)] = []) -> (Str, Str)` | a form with files as a browser sends it: the Content-Type and the body, for `post` or a request in a test |
| `r.cookie(name) -> Option[Str]` | a cookie the browser sent |
| `resp.with_cookie(name, value, lasts: Int[ms] = 0ms, path = "/", domain = "", secure = true, http_only = true, same_site = "Lax") -> Response`, `resp.without_cookie(name, path = "/", domain = "", secure = true) -> Response` | the response with a cookie for the browser to keep (until it closes, without `lasts`), or to forget. Unless told otherwise it goes over HTTPS only, page scripts cannot read it, and requests other sites make do not carry it. A value may hold anything: what a cookie cannot is escaped, and `r.cookie` reads it back. A name, path, domain or `same_site` that could not be written panics. `secure: false` is for a program served over plain HTTP |
| `redirect(to, status = 303) -> Response` | sends the browser to `to`. After a 303 it gets the page whatever the request was, so reloading does not send a form again |
| `from_other_site(r, trusted: List[Str] = []) -> Bool` | true when a page of another site made the browser send this POST, PUT, PATCH or DELETE (below) |
| `cors(handler, allowed: List[Str], credentials: Bool = false, expose: List[Str] = []) -> fn(Request) -> Response` | the handler, for pages of the `allowed` origins too (below) |
| `compressed(handler, min: Int = 1024) -> fn(Request) -> Response` | the handler, its answers compressed with zstd or gzip, whichever the client takes (below) |
| `gzipped(handler, min: Int = 1024) -> fn(Request) -> Response` | the same with gzip only |
| `files(fs) -> Files`, `site.answer(r) -> Response`, `site.send(mut call) -> Result[(), IoError]` | the files of a folder, with ETags and ranges (below) |
| `file_type(name) -> Str` | the Content-Type of a file, by the end of its name; `application/octet-stream` for one it does not know |
| `rate_limit(clock, requests, per = 1s, burst = 0, clients = 16384) -> fn(Str) -> Option[Int[ms]]` | counts what each client asks for (below) |
| `limited(handler, limit, proxies = 0)`, `limited_by(handler, limit, by) -> fn(Request) -> Response` | the handler, for as many requests as `limit` lets through; the others get 429 (below) |
| `client_address(r, proxies = 0) -> Str`, `client_network(r, proxies = 0) -> Str` | the IP address `r` came from, without a port; `client_network` gives the first 64 bits of an IPv6 one |
| `on(pattern, handler) -> Route`, `type Route = (Str, fn(Request, Params) -> Response)` | a route, its pattern checked now (a malformed one panics) |
| `struct Params`, `p.get(name) -> Option[Str]`, `p.int(name) -> Option[Int]`, `p.all(name) -> List[Str]`, `p.pairs() -> List[(Str, Str)]` | what a pattern captured, a query's fields or a form's, percent-decoded; `int` is `None` unless the value is a whole number; `all` gives every value of a repeated field, and `pairs` every name and value in order |
| `serve(listener, count, handler) -> Int` | the same for `count` connections; returns how many requests were answered |
| `serve_conn(conn, handler) -> Int` | answer requests on one connection until the client closes it or asks to (`Connection: close`, or HTTP/1.0 without keep-alive); 400 and close on a malformed request, 500 if the handler panics, headers only for HEAD |
| `handle(conn, handler) -> Bool` | answer one request, then close |
| `accept_forever(listener, f) -> IoError` | run `f: fn(Conn) -> Int` on each accepted connection in its own task, until accepting fails; an `interleaved` group too |
| `serve_stream(conn, handler) -> Int` | like `serve_conn` for a handler `fn(Request, Conn) -> Result[(), IoError]` that writes its own response; an error or panic closes the connection |
| `server(clock) -> Server`, `struct Server { head_ms, body_ms, write_ms, idle_ms, conn_ms, stop_ms, max_body, log_panics, streams, uploads }` | time limits for a server's connections (below), defaults 10 s, 30 s, 30 s, 60 s, 10 minutes and, to stop, 25 s; `0` turns one off. `max_body` (8 MiB) is the largest request body: `{ http.server(clock) with max_body: 100MiB }`. `log_panics` (`true`) writes a line to stderr for each handler that panics and each body over `max_body` (below); `false` turns that off. `streams` gives, for a request answered on the connection itself (a WebSocket, a body with no end), the function that does it, `fn(Conn) -> Result[(), IoError]`; the connection is closed after it, and the other requests go to the handler. `\|_\| None` unless given. `uploads` gives the function that answers a request while its body arrives (below) |
| `panic_line(method, path, message) -> Str` | the line a server writes to stderr when a handler panics: `http: GET /todos/7: handler panicked: index 3 is out of range for a list of length 2`, with control characters in the three parts escaped (`\n`, `\r`, `\t`, `\u001b`), so it is always one line |
| `s.serve_forever(listener, handler)`, `s.serve(listener, count, handler)`, `s.serve_conn(conn, handler)`, `s.serve_stream(conn, handler)` | the functions of the same name, within the limits of `Server` `s` |
| `s.serve_until(listener, stop, handler) -> Result[(), IoError]` | `s.serve_forever` until the channel `stop` closes or gives a value, then stop cleanly (below): `Ok(())` once every connection has ended, or the error if accepting failed |
| `s.serve_stream_until(listener, stop, handler) -> Result[(), IoError]` | the same for `s.serve_stream`'s handlers |
| `accept_until(listener, stop, clock, stop_ms, f) -> Result[(), IoError]` | `accept_forever` until `stop`, for a server of your own: `f: fn(Conn, Chan[()]) -> Int` also gets a channel that closes when the stop begins, and what still runs `stop_ms` later is cancelled |
| `serve_raw(listener, handler) -> IoError`, `serve_raw_conn(conn, handler) -> Int`, `s.serve_raw(listener, handler)`, `s.serve_raw_conn(conn, handler)`, `s.serve_raw_until(listener, stop, handler)` | `serve_forever`, `serve_conn` and `serve_until` for a raw handler, `fn(Raw, mut Reply)` (below) |
| `s.serve_calls(conn, handler) -> Int`, `s.serve_calls_until(listener, stop, handler) -> Result[(), IoError]` | `serve_conn` and `serve_until` for a handler that reads the body and writes the answer in pieces, `fn(mut Call) -> Result[(), IoError]` (below) |
| `proxy(url) -> Result[Proxy, Str]`, `p.address() -> Str` | a proxy that connections go through (below) |
| `upstream(net, url, idle: 32, name: "", through: None) -> Result[Upstream, IoError]`, `up.open(method, path, headers: [], length: None, chunked: false, until: None) -> Result[Exchange, IoError]`, `up.close_idle()` | requests to one server whose bodies, and whose answers', go through in pieces (below) |
| `struct Raw { version, body, .. }`, `r.method_is(method) -> Bool`, `r.path_is(path) -> Bool`, `r.method()`, `r.path()`, `r.header(name) -> Option[Str]`, `r.headers() -> List[Header]` | a request as it was received; each part is read out of the received bytes when asked for |
| `struct Reply`, `out.send(status, content_type, body)`, `out.send_with(status, headers, body)`, `out.send_message(message: Bytes)`, `out.closing() -> Bool` | where a raw handler's answer goes: one of the three, once. `send_message` sends a whole message made ahead of time as it is; `closing` is whether the connection closes after it |
| `write_head(conn, status, headers)`, `write_chunk(conn, piece)`, `end_body(conn)` | write a response whose body follows in pieces (`Transfer-Encoding: chunked`) |
| `events(conn, headers = []) -> Result[Events, IoError]`, `e.send(data, event = "", id = "")`, `e.ping()`, `e.finish()` | write a stream of server-sent events, for a page's `EventSource` (below) |
| `read_request(conn)`, `write_response(conn, r)` | one message on a connection; `write_response` says the connection will close |

Through a proxy: `request`, `request_fold`, `request_lines`, `client`, `upstream`, `websocket.connect` and `websocket.open` take `through: Some(p)`, where `http.proxy("http://proxy:3128")?` is a proxy that is asked with `CONNECT`, also for `http://` addresses, and `http.proxy("socks5://127.0.0.1:1080")?` (or `socks5h://`) one that speaks SOCKS 5. `user:password@` before the host is sent to a proxy that asks for it. An address without a scheme is an `http://` one, the port is 80 or 1080 when there is none, and a proxy that is itself reached over TLS (`https://`) is refused. The proxy looks up the server's name. TLS is with the server: its certificate is checked against its own name, and the proxy sees only where the connection goes. The `Net` needs the proxy's address, `p.address()`, and not the server's, so what can be reached through a proxy is the proxy's to decide: a program that may reach one may reach all that the proxy lets it. A proxy that refuses is an `Err(Failed("the proxy proxy:3128: it answered 502 Bad Gateway for example.com:443"))`. Nothing reads `HTTP_PROXY` or `HTTPS_PROXY`: that is for the program to do.

Messages are read strictly, against request smuggling (RFC 9112): lines end in CRLF, and a bare CR or LF, a NUL, a folded header line, a header name that is not a token (`Content-Length : 5`), a control byte in a header value, a Content-Length that is not digits or two that differ, a Transfer-Encoding other than `chunked`, one beside a Content-Length, one in an HTTP/1.0 request, a control byte or a leading space in the line of a chunk's size, and a byte above 127 in the target is a malformed request (400, connection closed). So is an HTTP/1.1 request without a Host header, one with two, and a Host that is not a name or an address with maybe a port (an empty one is taken). The client refuses the same in a response, except that a Transfer-Encoding not ending in `chunked` reads to the end of the connection. Writing is strict too: `write_response`, `write_head` and the client return an error, with nothing sent, for a header name that is not a token, a value holding CR, LF, NUL or another control byte (response splitting), a status outside 100 to 999, a Transfer-Encoding header on a whole message, or a Content-Length that is not digits; `write_head` also refuses Content-Length and Transfer-Encoding, since it frames the body itself. A handler of `serve_conn` or `handle` whose response cannot be sent gets 500 instead.

Limits: request heads up to 64 KiB (more gets 431, or 414 when it is the target that is too long), request bodies up to 8 MiB, or a `Server`'s `max_body` (read whole, chunked or not; more gets 413). A connection may carry any number of requests.

A request whose body is too large never reaches the handler, so the server says so on stderr, as `http: body too large: POST /upload: 9000000 bytes, and the limit is 8388608` (`chunked` in place of the size when the client did not give one), unless the `Server`'s `log_panics` is `false`. After the 413 a `Server` goes on reading what the client still sends, and drops it, until nothing has come for half a second and for 5 s at most: closing at once would reset the connection, and a client that sends its whole body before it reads would lose the answer.

A request whose target names the host as well (`GET http://example.com/a?b HTTP/1.1`, as a proxy is asked) reaches the handler with the path alone (`/a?b`) and that host as its Host header, whatever the header said (RFC 9112 3.2.2). A client that sends `Expect: 100-continue` and waits is sent `100 Continue` when the server is about to read the body. A server that has a clock, so one made with `http.server(clock)`, puts a Date header in every response that has none, except a raw handler's `send_message`; one without a clock does not (RFC 9110 6.6.1).

A handler that panics does not stop the server: the request gets 500 (`serve_conn`, `serve`, `serve_forever`, `handle`) or its connection is closed (`serve_stream`), and the server writes `panic_line` for it to stderr, one line per panic, with the request's method and path and the panic's message. Stderr is always granted (section 9), so this takes no capability: the line goes out through the runtime's own helper, as an uncaught panic's message does. A `Server` with `log_panics = false` writes nothing; to send the message somewhere else, turn it off and catch the panic in the handler yourself (`catch(|| inner(req)) ?? ...`).

Time limits come from a `Server`, `http.server(root.clock)`, whose methods serve as the functions do. Without one, a client may take as long as it likes, so one that sends a byte now and then (slowloris) holds a task forever: use a `Server` for anything that listens on a network. Its limits: `head_ms` for a request's line and headers, from when the server starts waiting for them (the first request) or from its first byte (later ones); `body_ms` for the body after the headers; `write_ms` for sending the response; `idle_ms` for a kept-alive connection waiting for its next request; `conn_ms` for the whole connection, handlers included, after which its task is cancelled. A request that runs out of time once it has started gets 408 and the connection closes; a client that sends nothing, or stays idle too long, is closed without a reply. The reads and writes use `Conn.read_within` and `write_within`, so the limits cost about nothing per request; `conn_ms` is a group with a deadline per connection. `serve_forever` runs each connection as a task that returns `()`, which the group frees as soon as it ends (section 10), so a server's memory stays flat however long it runs.

A server that stops cleanly is given the channel that says when:

```
fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on("0.0.0.0:8080")?
    http.server(root.clock).serve_until(l, root.signals.stop_requested(), handler)
}
```

When `stop` closes (section 10; a SIGTERM or SIGINT, above), the listener is closed, so new connections are refused. A request under way, or whose first bytes have arrived, is answered, with `Connection: close`. A kept-alive connection waiting for its next request is closed at once, and one that has sent nothing yet has a second to send its first. `serve_until` returns as soon as the last connection has ended; those left `stop_ms` after the stop are cancelled, as at a deadline, and closed. 25 s is under the 30 Kubernetes allows; `docker stop` allows 10, so set `stop_ms` lower there. A handler that writes a stream with no end of its own should capture `stop` and end it then (`stop.recv()` in its `select`), or it is cut off. As with any HTTP/1.1 server, a request sent on an idle connection just as it closes is lost, and clients send it again on a new one.

```
use http

fn hello(r: http.Request) -> http.Response {
    http.text(200, "hello from {r.path}")
}

fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on("127.0.0.1:8080")?
    Err(http.serve_forever(l, hello))
}
```

The handler is a plain function value, so it gets no capability unless a closure captures one.

The `metrics` module (below) counts and times a list of routes and serves the result in the Prometheus format: `reg.instrument(clock, routes) + [reg.route()]`.

The `trace` module (below) answers each request of a list of routes in a span that continues the trace the request came with: `tr.instrument(routes)`, or `tr.routes(...)` for handlers that take their span.

A route pattern is a method, one space and a path (`"GET /todos/:id"`), or a path alone for any method. The path starts with `/`; in it `:name` matches one segment and `*name`, which must be last, matches the remaining segments joined with `/`, possibly none. `route` drops the query string, splits the path on `/`, ignores empty segments (so `/todos/` is `/todos`) and percent-decodes each one, answering 400 if an escape is malformed; literal segments are compared after decoding, and `..` is a segment like any other. Routes are tried in order and the first whose path and method match wins; a GET route also answers HEAD, and 405's `Allow` lists the methods of every route whose path matched, with HEAD when GET is there. The 404 and 405 bodies are plain text. A malformed pattern (no leading `/`, a method that is not a token, more than one space, `*name` before the end) panics in `on`, or in `route` for a tuple built by hand.

The names a handler reads are checked when the program is built: under `"GET /todos/:id"`, `p.int("idd")` is E0185, which says what the path has.

- It is checked where the path is a string in the call of `http.on`, of `trace.on`, or of `get`, `query`, `post`, `put`, `patch` and `delete` of `api`, and the name is a string too. A path that the program puts together (`"GET {base}/:id"`), a route written as a tuple, and a handler that another function makes (`signed_in(|r, p, user| ...)`) are not checked: what they give is known when the program runs.
- The handler is a closure, or a function of the program by name. The `Params`, the `Call` or its `params` are followed into the functions and methods they are passed to, in other modules too.
- A function that several routes use may ask with `p.get`, `p.int` and `p.all` for a name that only some of them have, since those say when it is not there. It is an error when none has it, and all the routes are known.
- `c.str` and `c.int` of a `Call` give `""` or answer 404 without the name, so every route that reaches them must have it. Where one may not, `c.params.get(name)` gives an `Option`.
- The path itself may have names that nothing reads.

```
use http

fn routes(db: sql.Db) -> List[http.Route] {
    [
        http.on("GET /todos", |r, p| list(db)),
        http.on("GET /todos/:id", |r, p| match p.int("id") {
            Some(id) => show(db, id),
            None => http.text(404, "no such todo"),
        }),
    ]
}

fn main(root: Root) -> Result[(), IoError] {
    let api = routes(sql.open(root.fs, "todos.db")?)
    let l = root.listen.on("127.0.0.1:8080")?
    Err(http.serve_forever(l, |r| http.route(r, api)))
}
```

A form posted to a program is read with `r.form()`, and answered with a redirect:

```
fn save(r: http.Request) -> http.Response {
    if http.from_other_site(r) {
        return http.error_page(403, "This form came from another site.")
    }
    let theme = r.form().get("theme") ?? "light"
    http.redirect("/").with_cookie("theme", theme, lasts: 365d)
}
```

A form that sends files has `enctype="multipart/form-data"`, and `r.form()` reads it as any other form, with its files:

```
let form = r.form()
if let Some(why) = form.problem() {
    return http.text(400, why)
}
let Some(photo) = form.file("photo") else { return http.text(400, "choose a photo") }
fs.write("photos/{id}", photo.body)?
```

- `body` is what is in the file, any bytes. `name` is the file's name on the sender's machine, without its folders, and `content_type` what the sender says it is (`application/octet-stream` when it says nothing). Neither can be trusted: store a file under a name of your own, and look at its first bytes to know what it holds.
- A file field left empty sends no file: `file` is `None`. A field that sends a file is not among `get`, `all` and `pairs`.
- The whole form is in memory, up to the server's `max_body` (8 MiB; a larger one is a 413 before the handler runs). Raise it for larger files: `{ http.server(clock) with max_body: 50MiB }`.
- `problem` tells a body that was cut short, has no boundary, more than 1000 parts, or more than 16 KiB of headers in one, from a form with nothing in it. Without asking, such a form is empty, so its fields are missing.

A body too large for memory is read a piece at a time, by the function that a `Server`'s `uploads` gives for its request, in place of the handler:

```
fn save(fs: Fs, mut body: http.Body) -> Result[http.Response, IoError] {
    fs.write("upload", "")?
    let mut piece = body.read()?
    while piece != "" {
        fs.append("upload", piece)?
        piece = body.read()?
    }
    Ok(http.text(201, "kept"))
}

// in main:
let s = {
    http.server(root.clock) with
    conn_ms: 1h,
    uploads: |r| if r.method == "PUT" { Some(|mut body: http.Body| save(fs, mut body) ?? http.text(500, "")) } else { None },
}
```

- `uploads` is asked once the headers of a request are read, unless it is a GET or HEAD, and sees an empty `body`. Requests for which it gives `None` (all, unless it is given) are read whole for the handler, as ever. What it or the function it gives does in a panic is as for a handler: 500.
- `body.read() -> Result[Str, IoError]` waits for the next piece and gives it, decoded if the body is chunked, and `""` at the end. It is an error when the client goes away before the end, breaks the framing or sends nothing for `body_ms`, and then so is every later `read`. `body.length() -> Option[Int]` is the Content-Length, `None` for a chunked body.
- `max_body` does not limit it: count what you read, or look at `length`, and answer 413 when it is too much. `conn_ms` (10 minutes) still ends the whole connection, so raise it for uploads that take longer.
- A client that asks to be told to go on (`Expect: 100-continue`, as curl does for a large file) is told so by the first `read`. So a function that answers 401 or 413 without reading is not sent the body.
- The connection goes on to the next request only if the body was read to its end. Otherwise it is closed after the answer, once the client has had up to 5 seconds to stop sending.
- Only `serve_conn`, `serve`, `serve_forever` and `serve_until` of a `Server` ask `uploads`. `serve_stream` and `serve_raw` read each body whole.

Where both the body and the answer come in pieces, `serve_calls_until` gives the handler a `Call`, and `upstream` does the same for a client. The two together make a proxy, whose memory does not grow with what goes through it:

```
fn pass(files: http.Upstream, mut c: http.Call) -> Result[(), IoError] {
    let mut x = files.open(c.request.method, c.request.path)?
    defer x.end()
    let r = x.head()?
    c.send_head(r.status, r.headers.filter(|h| h.name.to_lower() == "content-type"))?
    while true {
        let piece = x.read()?
        if piece == "" { return c.finish() }
        c.send(piece)?
    }
    Ok(())
}

// in main:
let files = http.upstream(root.net, "http://files:8080")?
http.server(root.clock).serve_calls_until(l, stop, |mut c: http.Call| pass(files, mut c))?
```

- A `Call` has the `request`, with an empty `body`; `client`, the address of who asks; and `body`, an `http.Body` as above. `c.whole()` reads the body and gives the request with it, for a handler that takes one (`c.respond(app(c.whole()?))`); one that is too large it answers itself. `c.send_head(status, headers, length)` starts the answer, `c.send(data)` sends a piece and `c.finish()` ends it; without a `length` the answer is chunked. The head leaves with the first piece, or by `c.flush()`. `c.respond(response)` answers with a whole response. The server writes Connection, Date and the length itself, and refuses headers that would say the length another way. `c.body.arrived()` says whether the next piece of the body, or its end, would come without a wait.
- A handler that panics or returns an error before its answer began has 500 sent for it. After that the connection is cut, which tells the client that the answer is not whole. `body_ms` and `write_ms` limit each wait, `conn_ms` the whole connection.
- `c.take() -> Result[(Conn, Str), IoError]` gives the connection, and what the client sent after its request, for a protocol that goes on in place of HTTP, such as after a 101. The server closes the connection when the handler returns.
- An `Upstream` is one server, with up to `idle` connections kept open for the next requests. `up.open` sends a request; one with a body gives its `length` or `chunked: true`, and then `x.send(data)` and `x.finish()`. `x.head()` waits for the status and headers, `x.read()` gives the next piece of the answer and `""` at its end, `x.arrived()` says whether that would come without a wait, and `x.end()` is called when done: it keeps the connection if the exchange was complete, and closes it otherwise. After a 101, `x.take()` is as for a `Call`.
- Both ends also work over HTTP/2, with the same handler: `http2`'s `serve_both_until` gives it a `Call`, and `http2.upstream` an `Upstream` (section on `http2`). There `c.body.trailers()` and `x.trailers()` are the header fields that came after the body, once it was read to its end, `c.finish(trailers)` and `x.finish(trailers)` send some (HTTP/1.1 leaves them out), `c.request.version` is `"HTTP/2"`, and `take` is an error, as is a 101. `c.wait_gone()` returns once an HTTP/2 client wants no answer any more, for a task beside the one that answers; over HTTP/1.1 it waits until it is cancelled.
- For a module that speaks another version of HTTP, as `http2` does: `http.upstream_by(net, url, by)` is an `Upstream` whose requests go by the `http.Carrier` that `by` gives, `s.answer_by(c, request, length, wire, handler)` answers a request that came over an `http.Wire`, and `s.serve_calls_after(c, text, told, handler)` is `serve_calls` once `text` was read from the connection.
- `until: Some((clock, moment))` is when the exchange must be over, and `x.until` changes it. Past it every wait is an error that starts with `timed out after`.
- One task may send while another reads, each with a copy of the `Exchange`. The answer can be there before the sending task has seen that its last piece left, so wait for that task a moment before you cancel it: `c.body` goes on to the next request only if the task that read it to the end gives it back. A kept connection that the server closed as the request left is replaced by a new one, if the request has no body and is not a POST or PATCH.
- `multipart` writes a form as `form` reads it. Names may hold anything: `"` and the ends of lines are written `%22`, `%0D` and `%0A`, as browsers do, and read back.

`from_other_site` keeps other sites from acting in a visitor's name (cross-site request forgery), without a hidden token in each form. A browser sends the visitor's cookies along with a form that another site's page posts, and says where the request came from in `Sec-Fetch-Site`; for browsers from before 2023, which do not, `Origin` is compared with `Host`. A request with neither header is not from a browser, or from a very old one, and counts as the site's own. A GET, HEAD or OPTIONS never counts as another site's, so they must change nothing. Another subdomain or port is another site; `trusted` lists the origins (`"https://admin.example.com"`) that are not.

`cors` lets pages of other origins call the server. A page served from `https://app.example.com` that calls `https://api.example.com` gets no answer unless the API names its origin, and neither does one on `http://localhost:5173` in development:

```
let handler = http.cors(|r| http.route(r, routes), ["https://app.example.com", "http://localhost:5173"])
```

- An origin is a scheme, a host and a port if it is not the usual one, with no `/` at the end; anything else panics when the handler is made. `"*"` is any origin.
- Before a request that a form could not make (JSON, an Authorization header, a PUT) the browser asks with an OPTIONS. For an allowed origin `cors` answers it with 204, letting through the method and headers it names for 10 minutes, and `handler` does not see it.
- `credentials` lets those pages send the visitor's cookies too. With `"*"` it panics, since any site could then read what the visitor may. `expose` names headers of the answer that a page may read beyond the usual few, `["ETag"]`.
- It keeps nothing out: a client that is no browser never asks, and the request of an origin that is not allowed still runs, without the page seeing the answer. `from_other_site` is for that.

`compressed` compresses answers of `min` bytes or more that are text, JSON, a script, XML, SVG or WebAssembly, with what the request's Accept-Encoding takes: zstd, which makes them smaller in less time and which most browsers take, or gzip. `gzipped` only makes gzip. They leave alone an answer that has a Content-Encoding, a 206, and one whose Cache-Control says `no-transform`. A strong `ETag` becomes a weak one (`W/"..."`), so compare `If-None-Match` without the `W/`, as `files` does. Leave out pages that show a secret beside something the sender chose: how well they compress tells the two apart (BREACH). Around both, `http.cors(http.compressed(handler), origins)`.

#### Servers that fail or are slow

A plain client waits for an answer as long as it takes, and asks once. `guarded` keeps a program from being held up by a server it depends on:

```
let c = http.client(root.net).guarded(http.guard(root.clock))
let r = c.get("http://prices/today")?
```

- **Time limits.** A try that takes longer than `try_ms` is given up, and a request is over after `all_ms`, its tries and waits together: `Err(TimedOut(..))`.
- **Trying again.** A try that gets no answer, or 429, 502, 503 or 504, is made again, up to `tries` in all. Before it the client waits up to `wait_ms`, doubled each time up to `max_wait_ms`, and at random from half of that to all of it, so that programs which failed together do not come back together. A `Retry-After` that asks for more is followed. When there are no more tries, or no time left for the wait, the last answer or error is the result.
- **What is sent once.** The server may have acted on a request that got no answer, so a POST or a PATCH is made again only if none of it was sent (the connection was refused, say) or it has an `Idempotency-Key` header, by which a server that keeps them (`idempotency`, below) knows it has seen it. Its 409 with a `Retry-After`, which says that the first is still being carried out, is asked again too. Other methods must be safe to repeat, as HTTP says they are.
- **Leaving a server alone.** Once `fails` of the last `of` tries of a server got no answer or a 5xx, requests to it are `Err(Refused(..))` at once for `open_ms`: the program does not wait for what will not come, and the server gets room to recover. Then one request is let through. If it goes well all are, and otherwise the server is left alone again. A server is a scheme, a host and a port.
- What the `Net` does not allow is `Err(Denied(..))` at once, and counts for nothing. Neither does a request that the program itself gives up, by a `time.within` around it that is shorter than `try_ms`: set `try_ms` and `all_ms` instead.
- Copies of the client share what it knows, and it is kept in memory for up to 1024 servers that failed lately. So make one client for the program, not one for each request. Each replica of a program finds out by itself.
- `report` is called with a line for each request made again and each server left alone or asked again, for a log: `http: GET to prices:80: 503; again in 84 ms`. It names no path or query, which may hold secrets.
- It is for `c.request`, `c.get` and `c.post`. `request_fold`, `request_lines` and `upstream` are not guarded.

The fields to change, as in `{ http.guard(clock) with tries: 5 }`:

| Field | Default | |
| --- | --- | --- |
| `try_ms` | `10s` | the longest a try may take, from connecting to the end of the answer; `0` for no limit. Raise it for large answers |
| `all_ms` | `30s` | the longest all of a request may take; `0` for no limit |
| `tries` | `3` | how many times a request is made at most; `1` never makes it again |
| `wait_ms`, `max_wait_ms` | `100ms`, `5s` | the longest wait before the second try, and before any |
| `fails`, `of` | `10`, `20` | how many of how many last tries must fail for the server to be left alone; `fails: 0` for never, and `of` is at most 62 |
| `open_ms` | `10s` | how long it is left alone |
| `report` | nothing | `fn(Str)`, told what happens |

#### Files

`files` gives out what is in a folder:

```
let site = http.files(root.fs.under("public").read_only())
let app = http.compressed(|r| site.answer(r))
http.server(root.clock).serve_until(l, root.signals.stop_requested(), app)?
```

- A GET or HEAD of `/docs/a%20b.css` is answered with `docs/a b.css`, and one of a folder with its `index.html`; when the address of a folder does not end in `/`, a 301 adds it, so that the links in the page work. Everything else is 404, or 405 for another method. Nothing outside the `Fs` is reached, by `..` or by a link, and names that start with `.` are 404, except `.well-known`.
- Answers have an `ETag` (made of the file's time and size), `Last-Modified`, `Content-Type` by the name's end (`file_type`), `X-Content-Type-Options: nosniff` and `Cache-Control: no-cache`: a browser keeps the file and asks each time whether it is still the same, which is answered with a 304 and no body. `If-None-Match`, `If-Modified-Since`, `If-Match`, `If-Unmodified-Since` and `If-Range` are followed as RFC 9110 says.
- One `Range` of bytes is answered with that part and a 206, so a download goes on where it stopped and a video can be jumped in; one past the end is 416. Several ranges at once are answered with the whole file.
- `site.answer(r)` holds what it sends in memory and panics for more than `max`. For larger files, `site.send(mut c)` answers a `Call` (`serve_calls_until`, below) by reading and sending 256 KB at a time. When a file changes while it is sent, the connection is cut, so that nobody keeps a mix of two.
- `site.answer_file(r, path)` and `site.send_file(mut c, path)` answer with the file at `path`, whatever the request's own path is: from a route (`"GET /assets/*path"`), or once it is known that the visitor may have it. `site.find(r, path)` gives the status, the headers and the body in pieces (`found.read()`), for a server of another kind, such as `http2`.
- The fields to change, as in `{ http.files(fs) with cache: "public, max-age=3600" }`:

| Field | Default | |
| --- | --- | --- |
| `cache` | `"no-cache"` | the Cache-Control; `""` for none. For files whose names change when they do, `"public, max-age=31536000, immutable"` |
| `index` | `"index.html"` | the file a folder answers with; `""` for none |
| `hidden` | `false` | whether names that start with `.` are given out |
| `compressed` | `false` | whether `app.js.zst`, `app.js.br` or `app.js.gz` is sent for `app.js` when it is there and the client takes it |
| `max` | `64MiB` | the most that `answer` holds in memory |

#### Rate limits

```
let limit = http.rate_limit(root.clock, 100, per: 1min)
let app = http.limited(|r| http.route(r, routes), limit)
```

- `rate_limit` gives a function that counts one request of the client named: `None` lets it through, and `Some(wait)` is how long until the next one would be. A client may make `requests` in each `per`, spread out, and up to `burst` at once (as many as `requests` when it is 0). One that is refused is not counted. It may be used without `http`: to count sign-ins by user name, say.
- `limited` answers what is refused with 429 and a `Retry-After` in seconds. It counts by IP address, and an IPv6 client by the first 64 bits, any address of which one visitor can take. `limited_by(handler, limit, by)` counts by what `by: fn(Request) -> Str` gives, such as who signed in. A name that anyone can make up, such as an API key that is not checked, limits nobody.
- Behind a balancer or an ingress all requests come from its address. `proxies` says how many of them are in front, each of which adds the address it was asked from to `X-Forwarded-For`. A number that is too high lets a client choose its address, and one that is too low counts everyone as one.
- Up to `clients` are remembered, in memory taken at the start; past that, those who are nearest to having their whole allowance back are forgotten. Each program counts by itself: with three replicas, a client may get three times as much.

Server-sent events, which a page reads with `new EventSource("/changes")`, are for a handler of `serve_stream`:

```
fn changes(r: http.Request, c: Conn) -> Result[(), IoError] {
    let e = http.events(c)?
    for change in changes_after(r.header("last-event-id")) {
        e.send(json.encode(change), id: change.id.to_str())?
    }
    e.finish()
}
```

`data` may have any number of lines; an `event` or `id` of more than one is an error. `event` names it for `addEventListener`, and without it `onmessage` gets it. A page that loses the connection comes back by itself, with the last `id` it got in `Last-Event-ID`; after `finish` too, unless it closes its `EventSource`. `ping` sends what the page ignores: every 15 seconds or so it keeps proxies from closing a quiet stream, and is an error once the page has gone. Over HTTP/1.1 a browser opens six connections to a host at most, all its tabs together.

A streamed response:

```
fn numbers(r: http.Request, c: Conn) -> Result[(), IoError] {
    http.write_head(c, 200, [http.Header { name: "Content-Type", value: "text/plain" }])?
    for n in [1, 2, 3] {
        http.write_chunk(c, "{n}\n")?
    }
    http.end_body(c)
}

// in main: http.accept_forever(l, |c| http.serve_stream(c, numbers))
```

A raw handler is for a server where building a `Request` and a `Response` costs more than the work it does. It gets the request as the bytes that were received, makes a `Str` only for the parts it asks for (`path_is` and `method_is` make none), and writes its answer into the buffer the connection sends:

```
fn app(r: http.Raw, mut out: http.Reply) {
    if r.path_is("/health") {
        out.send(200, "text/plain", "ok")
    } else {
        out.send(404, "text/plain", "not found")
    }
}

// in main: http.server(root.clock).serve_raw(l, app)
```

Requests are read by the same strict rules and limits as for the other handlers, and a `Transfer-Encoding` must be exactly `chunked`. Answers to requests that arrived together (pipelined) are sent together, in order. The server adds `Content-Length` and `Connection`, and leaves the body out for HEAD, except in `send_message`, whose message goes out as it is: its framing is the handler's to get right. A handler that sends nothing, or a header or status that cannot go out, has 500 sent for it, and so does one that panics, as one that sends twice does. A raw handler does not run in an arena; use `arena.run` around work that allocates a lot.

### api

Routes that say what they take and give, in Limen's types, the TypeScript client that calls them, and their OpenAPI description. The types derive `shape` (section 4, Derive).

```
use api
use http
use shape

@derive(shape)
pub struct Todo { pub id: Int, pub title: Str, pub note: Option[Str] }

pub type NewTodo = Todo without id
pub type TodoPatch = optional Todo without id   // (section 4, Structs made from another)

pub fn todos(db: Db) -> List[api.Route] {
    [
        api.get("todo", "/v1/todos/:id", shape.of(), |c| find(db, c.int("id")?)),
        api.post("add", "/v1/todos", shape.of(), shape.of(), |_, new: NewTodo| add(db, new)),
        api.patch("change", "/v1/todos/:id", shape.of(), shape.of(), |c, p: TodoPatch| {
            save(db, { find(db, c.int("id")?)? with ..p })
        }),
        api.delete("remove", "/v1/todos/:id", |c| remove(db, c.int("id")?)),
    ]
}

// in main
let routes = api.routes(todos(db), |why| l.error(why))
http.server(root.clock).serve_forever(listener, |r| http.route(r, routes))
```

| Item | Meaning |
| --- | --- |
| `get(name, path, gives, f)` | a route that reads. `name` is the client's method, `path` a pattern of `http.on` without the method, `gives` the shape of what `f: fn(Call) -> Result[T, Fail]` returns, written `shape.of()` |
| `query(name, path, takes, gives, f)` | a `get` with fields in the address (`?done=true&limit=20`), read into the struct that `f: fn(Call, Q) -> Result[T, Fail]` takes: texts, numbers, `Bool`s and enums that hold nothing (without `@tagged`), an `Option` of one, or a `List` for a field that repeats |
| `post`, `put`, `patch` `(name, path, takes, gives, f)` | a route that is sent JSON, which `f: fn(Call, A) -> Result[T, Fail]` gets as an `A`. `post` answers 201, the others 200 |
| `delete(name, path, f)` | a route that removes: `f: fn(Call) -> Result[(), Fail]`, and the answer is 204 |
| `struct Route { name, method, path, status, input, output, .. }` | a route; `{ api.post(...) with status: 200 }` answers otherwise. `input` is `Nothing`, `Query(ty)` or `Body(ty)`, and `output` the type of the answer, if it has a body |
| `route.once(keys, redo = false, required = false) -> Route` | the route, run once for each `Idempotency-Key` (below) |
| `struct Call { request, params, key, .. }`, `c.str(name) -> Str`, `c.int(name) -> Result[Int, Fault]` | the request, the key of a route with `once`, and the path's `:name`: `str` is `""` when there is none, and `int` refuses what is no whole number with a 404 |
| `type Fail = Fault \| IoError`, `struct Fault { status, error }`, `fault(status, error) -> Fault` | what a handler fails with: `Err(api.fault(404, "no such todo"))` |
| `routes(rs, report: fn(Str)) -> List[http.Route]` | the routes for `http.route`, beside others if there are any. `report` gets a line for each `IoError` |
| `typescript(rs) -> Str` | the client (below) |
| `types(ts: List[shape.Type]) -> Str` | the TypeScript types alone, for values that go another way in the same JSON |
| `openapi(rs, title, version, servers: List[Str] = []) -> Str` | the OpenAPI description (below) |
| `encoder(shape) -> fn(T) -> Str`, `decoder(shape) -> fn(json.Value) -> Result[T, Str]`, `json_schema(ty: shape.Type) -> json.Value` | the same JSON for values that go another way, a queue or a tool's arguments: what writes it, what reads it and says what does not fit, and the JSON Schema (2020-12) of it, which stands alone, with the types it holds under `$defs` |

- **Values** are the JSON `json.encode` writes (section 19, json): a field that is `None` is left out, and an enum's variant that holds something is `{"Moved": [1, 2]}`, or `{"type": "moved", "x": 1}` with `@tagged("type")` on the enum, which TypeScript can narrow on. In an `Option[Option[T]]` field, which an `optional` struct has for a field that may be empty, a member left out is `None` and a `null` `Some(None)`; the client's type says `note?: string | null`, and that of an `Option[T]` field `note?: string`. A type with no JSON form (`Bytes`, a map whose keys are not `Str`) panics where the route is made.
- **A field's tags.** `@tag("hidden")` keeps a field here, a password's hash say: it is not sent, never read from a request (it must then be an `Option`), and in neither the client nor the OpenAPI description. `@tag("api.string")` on an integer sends it as a string, for ids past 2^53, which a JavaScript number does not hold exactly. `@tag("about=What it is for")` is the field's description in `openapi` and `json_schema`.
- **What is refused** is answered `{"error": "why"}`: a body or query that does not fit with 400 and the place (`` `items[2].title`: expected a string, found a number ``), a body whose Content-Type is not JSON with 415, a `Fault` with its status. A value outside a refined type, or too large for its integer type, is refused the same way (`` `items[2].port`: expected a whole number from 1 to 65535, found 0 ``). The check of the Content-Type also keeps other sites' forms out, as a browser sends JSON to another origin only when it may (`http.cors`). An `IoError` is a 500 that says "internal error", and `report` is told why.
- **What must not happen twice**, a payment say, is a route with `once`: `api.post("pay", "/v1/payments", shape.of(), shape.of(), |c, p| pay(db, p)).once(keys)`, with the `keys` of the module `idempotency` (below), which has the rules. A request with an `Idempotency-Key` that was here before gets the first one's answer, and the handler does not run. `c.key` is a text that stands for who asks and their key, for a service that takes such keys itself or a unique column. A route of `get` or `query` panics, as it only reads.

**The client.** `api.typescript(todos(db))` is a file for the frontend: an `interface` or `type` for each struct and enum, `ApiError`, and `client`.

```ts
import { client, ApiError } from "./api";

const api = client("https://api.example.com", { credentials: "include" });
const todo = await api.todo(7);                          // Todo
await api.add({ title: "milk" }, { signal });            // the last argument is fetch's own
await api.remove(8).catch((e) => { if (e instanceof ApiError && e.status === 404) return; throw e; });
```

`limen-lang/vite`, the Vite plugin of the npm package `limen-lang`, writes the file again each time a `.lmn` file of the API is saved, with `limen({ api: "../main.lmn" })`; the editor then knows the API as it is now. `limen-lang/react` and `limen-lang/vue` make hooks and composables of a client: `useRead("todo", 7)` is what a method that reads gives, and `useWrite("add")` calls one that changes something and loads again what the page shows. `api.$reads` tells them which methods read. Their README is `npm/README.md`.

A method of a route with `once` sends a key of its own with each call, and sends the request again, up to twice, when no answer came or a proxy answered 502, 503 or 504. To name the request yourself, so that it stays one after a reload of the page, give the key: `api.pay({ amount: 5 }, { key: order.id })`.

A method takes the path's parameters in order, then the query or the body, and throws an `ApiError` with the answer's `status` when it is refused. It needs `fetch` and nothing else. Two types of one name, from two modules or a generic one used twice, are told apart by a number (`Page`, `Page2`). Keep the file with the frontend, written by the program itself (`limen run main.lmn -- client > web/src/api.ts`), and let a test say when it is out of date:

```
test "the client is up to date" {
    assert_eq(embed("web/src/api.ts"), api.typescript(todos(db)))
}
```

**The description.** `api.openapi(todos(db), "Todos", "1.0.0")` is an OpenAPI 3.1 document, as JSON, for API browsers, gateways and the client generators of other languages (`limen gen --client` makes a Limen one). `version` is the API's own, and `servers` the addresses it is at. Make it once and serve it, or keep it in a file with a test as above:

```
let about = api.openapi(todos(db), "Todos", "1.0.0", ["https://api.example.com"])
let docs = http.on("GET /openapi.json", |_, _| http.json(200, about))
http.server(root.clock).serve_forever(listener, |r| http.route(r, routes + [docs]))
```

- A route's name is its `operationId`. Structs and enums are `components.schemas`, under the names they have in the client. The answer of a route that went well has its status, and every other one is `default`, with the schema `Error`.
- A field that is an `Option` is not `required`; an `Option` in a list, a map or a tuple may be `null`. An integer has a `format` of its size (`int64`, `uint8`), and one tagged `api.string` is a string of digits. An enum is an `enum` of strings, or a `oneOf` when a variant holds something or the enum has `@tagged`: then each is an object whose member is a `const`, with the struct's schema beside it.
- A path's parameters are strings, since a route does not say what `c.int` reads. OpenAPI has no `*rest`: it is a parameter like the others, and a `/` in it may be sent as `%2F`. Two routes whose paths differ only in the names of their parameters are one path there, with the names of the first; with one method as well, `openapi` panics.
- A refined type (section 4) is described as its base with its limits: `minimum` and `maximum`, or `minLength`, `maxLength` and `pattern`; one tagged `api.string` as a string of digits alone. Limen counts a `Str`'s length in bytes and JSON Schema in characters, so `minLength` is the fewest characters that many bytes can be, and the `description` gives the bytes. A pattern with `(?i)`, `(?m)`, `(?s)`, `\A` or `\z` is left out, as JSON Schema has none of them.
- The description says nothing of logins.

### html

HTML written with tagged strings (section 2), each value escaped, so text from outside the program never becomes markup. Pure functions.

```
use html

let items = html.join(todos.map(|t| html"<li>{t.title}</li>"))
let page = html"<h1>{title}</h1><ul>{items}</ul>"
http.html(200, page.to_str())   // a response with Content-Type text/html
```

- `html"..."` is an `html.Html`. A `Str` value is escaped (`&`, `<`, `>`, `"` and `'` become character references), so it is safe in an element or a quoted attribute value; an `Int`, `Float` or `Bool` is written as interpolation writes it; an `Html` value is put in as it is, so pieces nest; an `Option` of one of those is nothing when it is `None`. The literal text is the program's own markup.
- `Html` has a private field, so a program makes one only through a tagged string, `html.join(pieces)` (the pieces one after another), or `html.trusted(markup)`, which takes the markup as it is and is the one place to look for markup from outside the program. `h.to_str()` is the text, and `html.escape(s)` the escaping alone.
- Escaping is for text and attribute values. A value inside `<script>` or `<style>`, in an unquoted attribute, or in a URL attribute (`href="{url}"` with a `javascript:` URL) needs checking of its own.

### list

`sort_by(xs, less)` (stable merge sort, `less(a, b)` says whether `a` goes first; to sort by a key, use the method `xs.sort_by(key)`), `index_of(xs, x)`, `find_index(xs, pred)`, `range(lo, hi)`, `remove_at(xs, i)`, `insert_at(xs, i, x)`. All return new lists.

### collections

A heap, a deque and a set. Each is a value, as a list is: assigning one copies it, and the methods that change one take `mut self`, so it must be a `mut` place. Pure.

```
use collections

let mut h = collections.heap()
h.push(3)
h.push(1)
h.pop()     // Some(1)
```

- `Heap[T]` is a priority queue: `push` and `pop` take O(log n), `peek`, `len` and `is_empty` O(1). `collections.heap()` (for an `Ordered` `T`) pops the smallest item first; `collections.heap_by(less)` pops first the item that `less(a, b)` says goes before every other, so `heap_by(|a, b| a > b)` pops the largest first and `heap_by(|a: Task, b: Task| a.due < b.due)` orders structs by a field. `collections.heap_of(xs)` builds a smallest-first heap of `xs` in O(n). `h.pop()` and `h.peek()` are `None` when it is empty; `h.to_list()` is the items in the order `pop` would give them, the heap unchanged. Items that compare equal pop in no set order.
- `Deque[T]` is a queue open at both ends, a ring buffer that doubles when full: `push_back`, `push_front`, `pop_front` and `pop_back` take O(1) (amortized), and `get(i)` (the item `i` places from the front) O(1). Used as a FIFO queue it is `push_back` and `pop_front`. `collections.deque()` is empty and `collections.deque_of(xs)` holds `xs`, front first. `front()`, `back()`, `get(i)` and both pops are `None` past either end; `to_list()` is the items front first.
- `Set[T]` (for a `Key` `T`, as a map's keys) holds distinct values in the order they were first added: `add`, `remove` and `contains` take O(1) on average. `collections.set()` is empty and `collections.set_of(xs)` holds the distinct items of `xs`. `a.union(b)` is `a`'s values then `b`'s new ones, `a.intersect(b)` and `a.difference(b)` keep `a`'s order, and `a.is_subset(b)` says whether every value of `a` is in `b`. `to_list()` is the values in order and `iter()` reads them one at a time (an `Iter[T]`, section 6); removing a value that is not there does nothing.
- A heap and a deque keep the room they grew to, as a list keeps its capacity.

### format

Number formatting. Fixed decimals are the Float method `x.to_fixed(d)`; this module adds the rest. Pure functions.

| Item | Meaning |
| --- | --- |
| `thousands(n)` | `"1,234,567"` |
| `grouped(number, sep = ",")` | `sep` between groups of three digits in the integer part of a number already written out: `grouped(x.to_fixed(2), " ")` is `"1 234 567.89"` |
| `zero_pad(n, width)` | zeros after the sign up to `width` characters: `zero_pad(-7, 4)` is `"-007"` |
| `percent(x, decimals)` | `percent(0.4567, 1)` is `"45.7%"` |
| `hex(n)`, `base(n, radix)` | lowercase digits in base 16 or 2 to 36, with `-` for negatives: `hex(255)` is `"ff"`; another radix panics |
| `parse_base(s, radix)` | `Option[Int]`: digits in that base (either case) with an optional sign; `None` on anything else or overflow |
| `align_left(s, w)`, `align_right(s, w)`, `align_center(s, w)` | `s` padded with spaces to `w` characters for table columns; counts code points, not bytes |
| `width(s)` | the number of code points in `s` |

### regex

Regular expressions that never backtrack: a pattern compiles to a program for a Pike VM, which follows every way the pattern can match at once, so a search takes time proportional to the pattern size times the text length, whatever the pattern. `(a+)+$` on a long run of `a`s is as fast as any other pattern. Written in Limen.

| Item | Meaning |
| --- | --- |
| `compile(pattern) -> Result[Regex, Str]`, `must(pattern) -> Regex` | `must` panics on a bad pattern; use it for patterns written in the source |
| `r.matches(s)` | whether the whole of `s` matches |
| `r.find(s)`, `r.find_from(s, start)` | `Option[Match]`, the leftmost match (from byte `start`) |
| `r.find_all(s)` | `List[Match]`, left to right without overlaps; an empty match right after a match is skipped |
| `r.replace(s, template)`, `r.replace_first(s, template)` | `$1` or `${1}` is a group, `${name}` a named group, `$0` the whole match, `$$` a dollar sign |
| `r.replace_with(s, f)` | every match replaced by `f(match)` |
| `r.split(s)` | the pieces between matches; an empty pattern splits into characters |
| `escape(s)` | `s` with metacharacters escaped, to match it literally |
| `struct Match { text, start, end }`, `m.capture(i)`, `m.named(name)` | `start` and `end` are byte offsets; `capture(0)` is the whole match; a group that did not take part is `None` |

The syntax is a subset of RE2's: literals; `.` (any character but newline); classes `[abc]`, `[^a-z]`, `[\d_]`; `\d \w \s` and `\D \W \S` (ASCII); `\b \B` word edges; `^ $` (text start and end) and `\A \z`; `* + ? {n} {n,} {n,m}` (counts up to 1000), each lazy with a trailing `?`; `( )` captures, `(?: )` groups without capturing, `(?P<name> )` or `(?<name> )` name a capture, nested at most 250 deep (each capture inside another costs more at every byte searched); `|`; escapes `\n \t \r \f \v \0 \xHH` and `\` before any punctuation. Flags `(?i)` (ASCII case-insensitive), `(?m)` (`^` and `$` match at lines) and `(?s)` (`.` matches newline) apply from where they appear to the end of the pattern. Text is UTF-8: `.` and negated classes match whole characters, and a non-ASCII character is one unit for a quantifier; a byte of a pattern that does not start a well-formed character is a unit of its own, as `chars()` reads it, so `escape(s)` matches `s` whatever bytes it holds. Classes may list non-ASCII characters but not ranges of them, and a negated class cannot list them. Backreferences and lookaround are not supported, since they need backtracking. A Limen string needs `\{` for a literal brace, so `\d{4}` is written `"\\d\{4\}"`.

```
use regex

fn main(root: Root) {
    let date = regex.must("(?P<y>\\d\{4\})-(?P<m>\\d\{2\})-(?P<d>\\d\{2\})")
    match date.find("due 2026-12-01") {
        Some(m) => root.stdout.print("{m.named("d") ?? ""}/{m.named("m") ?? ""}"),
        None => root.stdout.print("no date"),
    }
    root.stdout.print(date.replace("2026-12-01", "$3.$2.$1"))
}
```

### time

Calendar dates and times as pure functions of epoch milliseconds (and `within`, a deadline for anything that waits), the `Int[ms]` that `Clock.now_ms()` returns, on the proleptic Gregorian calendar, without leap seconds. A function without `_at` or `_in` in its name works in UTC; `_at` takes a fixed offset from UTC, an `Int[min]` (`1h` or `60min` for +01:00) and `_in` a `Zone`. Named time zones with daylight saving rules, and the local zone, come from the system's tz database, which a `Clock` reads (section 11): no grant is needed, since every program has a `Clock` and the operating-system sandbox already lets the database be read, and a function that loads a zone shows `Clock` in its signature and in `limen caps`. After loading, a `Zone` is plain data and the functions using it are pure.

| Item | Meaning |
| --- | --- |
| `struct DateTime { year, month, day, hour, minute, second, ms, weekday, yday }` | `month` 1-12, `weekday` 1 (Monday) to 7 (Sunday), `yday` 1-366 |
| `parts(ms)`, `parts_at(ms, offset_minutes)` | the fields of a moment, in UTC or at an offset |
| `date(year, month, day)`, `from_parts(p) -> Int[ms]` | epoch milliseconds; out-of-range months, days and times roll over (`date(2024, 13, 1)` is 2025-01-01) |
| `iso(ms)` | `"2026-11-11T18:22:05.123Z"`; years outside 0-9999 get a sign and six digits |
| `iso_at(ms, offset_minutes)`, `iso_date(ms)` | `"2026-11-11T19:22:05.123+01:00"`, `"2026-11-11"` |
| `parse_iso_at(s) -> Result[(Int[ms], Int[min]), Str]` | `parse_iso` for text that says its offset, as RFC 3339 requires: the moment and the offset it was written with (`0min` for `Z`), so `parse_iso_at(iso_at(ms, 2h))` is `Ok((ms, 120min))`. Text without `Z` or an offset is an error |
| `parse_offset(s) -> Result[Int[min], Str]` | an offset alone: `Z`, `+02:00`, `-0330`, `+02` |
| `parse_iso(s) -> Result[Int[ms], Str]` | a date (midnight UTC) or date and time joined by `T` or a space, with optional seconds and fraction, then `Z`, an offset (`+01:00`, `+0100`, `+01`) or nothing (UTC); the error names the byte. A time an offset moves outside the years 0 to 9999 in UTC is an error, so `iso` can always write it back |
| `format(ms, layout)`, `format_at(ms, offset_minutes, layout)` | strftime-style: `%Y %m %d %H %M %S`, `%L` milliseconds, `%j` day of year, `%y`, `%I`, `%p`, `%u`, `%a %A %b %B` (English names), `%s` epoch seconds, `%z` (`+0100`), `%Z` (`UTC` or `+01:00`), `%%` |
| `seconds(n)`, `minutes(n)`, `hours(n)`, `days(n)` | a plain `Int` as a duration, an `Int[ms]`: `now + time.days(n)`. A number written in the code needs none of them: `now + 3d` |
| `add_months(ms, n)` | same time of day `n` months later, the day clamped to the month's end |
| `is_leap_year(y)`, `days_in_month(y, m)`, `month_name(m)`, `weekday_name(d)` | |
| `struct Zone { name }` | a zone: its offsets over history and the POSIX rule for times after the last listed change |
| `zone(clock, name) -> Result[Zone, IoError]` | the zone `name` (`"Europe/Madrid"`) from the system's database. `"UTC"`, `"Z"` and an offset (`"+02:00"`, `"-0330"`) give `utc()` and `fixed_zone` without the database, so they work where there is none; a name the database lacks, or one that is not a zone's name, is an `Err` |
| `local_zone(clock) -> Result[Zone, IoError]` | the zone the system is set to: the one `TZ` names when it is set (a zone of the database, or a POSIX rule such as `"UTC0"` or `"CET-1CEST,M3.5.0,M10.5.0/3"`; an `Err` when it is neither), else `/etc/localtime`, and UTC on a system with neither or with `TZ` set but empty. Its name is the database's, or the rule, when the system says it, else `"Local"` |
| `utc()`, `fixed_zone(offset_minutes)` | zones that need no database: UTC, and one always at an offset, named and abbreviated by it (`"+02:00"`) |
| `load_zone(fs, name) -> Result[Zone, IoError]` | reads `name` (`"Europe/Madrid"`; letters, digits, `/ _ - +`, no `..`) from a database the program brings or was granted, the directory of `fs` |
| `zone_from_tzif(name, data: Bytes) -> Result[Zone, Str]` | a zone from a TZif file's bytes (RFC 8536, versions 1 to 4), for zones shipped with a program (`embed_bytes`) |
| `offset_in(ms, z)`, `abbr_in(ms, z)`, `is_dst_in(ms, z)` | the offset as an `Int[min]` (rounded toward zero; only local mean times before about 1900 have seconds), `"CEST"`, `true` |
| `parts_in(ms, z)`, `iso_in(ms, z)`, `format_in(ms, z, layout)` | as `parts_at`, `iso_at` and `format_at` at the zone's offset then; `format_in`'s `%Z` is the abbreviation |
| `enum Local { Once(Int[ms]), Twice(Int[ms], Int[ms]), Never(Int[ms], Int[ms]) }` | what a date and time on a zone's clocks names. `Once(t)`: one moment. `Twice(first, second)`: clocks went back over it, so it happened twice, before the change and after it. `Never(shifted, change)`: clocks went forward over it, so it never happened; `shifted` is the moment it would have been had the clocks not moved (02:30 in a 02:00 to 03:00 change is 03:30) and `change` the moment they moved, the first one after the skipped time (03:00) |
| `local_in(p, z) -> Local` | what the fields of `p` name in a zone (`weekday` and `yday` are ignored; out-of-range fields roll over). Nothing is guessed: `match` on the result |
| `parse_iso_in(s, z) -> Result[Local, Str]` | `parse_iso` for text on a zone's clocks: without an offset it is local time in `z`, read as `local_in` reads fields; with `Z` or an offset it is `Once` of that moment |
| `from_parts_in(p, z)` | `local_in` when one answer will do: `Twice` gives the earlier moment, and `Never` the shifted one, after the change |
| `next_change_in(ms, z) -> Option[Int[ms]]` | the next moment after `ms` when the zone's offset, abbreviation or daylight saving changes; `None` when it never does again |
| `within(clock, ms, f) -> Result[T, IoError]` | runs `f: fn() -> Result[T, IoError]` with a deadline: its result, or `Err(TimedOut("timed out after {ms} ms"))`. `f` runs as a task of a group with that deadline (section 10), so at the deadline it stops at its next wait or checkpoint, its defers run and its sockets are closed. With `zone`, `local_zone` (a `Clock`) and `load_zone` (an `Fs`), the only functions here that take a capability |

```
use time

fn main(root: Root) {
    let now = root.clock.now_ms()
    root.stdout.print(time.format(now, "%A %d %B %Y, %H:%M UTC"))
    let due = time.parse_iso("2026-12-01T09:00+01:00") ?? 0ms
    root.stdout.print("{(due - now) / 1d} days left")
}
```

Local time, and a meeting at 02:30 on a night the clocks change:

```
use time

fn main(root: Root) -> Result[(), IoError] {
    let out = root.stdout
    let madrid = time.zone(root.clock, "Europe/Madrid")?
    out.print(time.format_in(root.clock.now_ms(), madrid, "%H:%M %Z, %A"))
    match time.parse_iso_in("2026-03-29T02:30", madrid) {
        Ok(Once(t)) => out.print("at {time.iso(t)}"),
        Ok(Twice(first, second)) => out.print("{time.iso(first)} or {time.iso(second)}?"),
        Ok(Never(_, change)) => out.print("no such time: the clocks move at {time.iso_in(change, madrid)}"),
        Err(m) => out.print(m),
    }
    Ok(())
}
```

Zone data is the tz database's as the system has it, so answers about a date change when the system's database is updated; a program that must give the same answers everywhere ships the zone files it needs (`embed_bytes` and `zone_from_tzif`, or `load_zone`). Offsets are in minutes: the local mean times in use before about 1900 have seconds, which are dropped.

### text

`repeat(s, n)`, `pad_left(s, width, fill = " ")`, `pad_right(s, width, fill = " ")`, `count(s, sub)`, `words(s)`, and byte tests `is_digit(b)`, `is_alpha(b)`, `is_space(b)` for use with `bytes()`.

### sql

SQL databases through SQLite, built on foreign functions (section 9) and the system's `libsqlite3` (on macOS it is part of the OS; on Linux install the SQLite development package; a WebAssembly build compiles its own, section 17). The module is trusted to call SQLite itself, so a program needs no foreign grant: `--grant fs=DIR` for a database file, and nothing for `sql.memory()`.

```
use sql

fn main(root: Root) -> Result[(), IoError] {
    let db = sql.open(root.fs, "app.db")?          // --grant fs=DIR
    db.exec(sql"CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER)")?
    db.exec(sql"INSERT INTO users (name, age) VALUES ({"Ada"}, {36})")?
    for row in db.query(sql"SELECT id, name, age FROM users WHERE age > {30}")? {
        root.stdout.print("{row.int("id") ?? 0} {row.text("name") ?? ""}")
    }
    db.close()
}
```

- `sql.open(fs, name)` opens or creates the database file `name` under the directory `fs` grants (the name is walked from the `Fs` as every `Fs` operation is), read-only when `fs` is read-only (the file must then exist). `sql.memory()` is a fresh in-memory database. Both return `Result[Db, IoError]`: `Denied` when the path is outside the grant, `Failed` with SQLite's message otherwise.
- `Db` is a plain value naming the connection, so `db.exec(q)` and `db.query(q)` take nothing else. It holds a random id in the runtime's handle table, not the connection's pointer, so a `Db` cannot be forged; code that holds one can change that database and nothing else. It can be passed to tasks, which share the one connection safely (SQLite serialises it). For queries that run in parallel, give tasks connections of their own. `db.close()` closes it once operations running in other tasks finish; after that every operation on it, and a second close, is `Err(Failed("sql: the database is closed"))`. One that is never closed stays open until the program exits.
- A statement is a `sql.Query`, its `text` and its `params`, and the functions that run one take nothing else, so values go in as parameters, never into the SQL text. A tagged string writes one (section 2): `sql"SELECT * FROM users WHERE name = {name} AND age > {age}"` is the text `SELECT * FROM users WHERE name = ? AND age > ?` with the parameters `name` and `age`. A value can be an `Int`, `Float`, `Str`, `Bytes`, `Bool` (`1` or `0`), a `sql.Value`, or an `Option` of one, NULL for `None`; another `sql.Query` is spliced in, its text and its parameters, so a query can be built from pieces (`let cond = sql"done = {false}"` then `sql"SELECT * FROM todos WHERE {cond}"`). `sql.ident(name)` is a name quoted as an identifier (`"name"`, a `"` in it doubled), for a table or column that is not known until run time: `sql"SELECT * FROM {sql.ident(table)}"`. Text built at run time goes through `sql.raw(text, params = [])`, where each `?` takes the next item of `params`, a `List[sql.Value]`, which is `sql.Null`, `sql.Int(n)`, `sql.Float(x)`, `sql.Text(s)` or `sql.Blob(bytes)`; the number of `?`s must match the list. `sql.raw` is the one way to put a `Str` into the text, so it is the one place to look for SQL injection.
- `exec` returns the number of rows changed. With no parameters its text may hold several statements separated by `;` (a schema); with parameters it must be exactly one.
- `query` runs one statement and returns every row as a `List[sql.Row]`; `query_one` returns the first, as an `Option`. A row holds `columns` (names) and `values`. `row.get(name)` is the `Value`; `row.int(name)`, `row.float(name)` (an integer reads as a float too), `row.text(name)` and `row.blob(name)` are `Option`s, `None` for NULL; `row.is_null(name)`. Asking for a column the row does not have, or reading one as the wrong type, panics: that is a bug in the query or the code, not a condition to handle.
- **Rows as structs.** `db.all(q)` returns every row read into a struct, `db.one(q)` the first as an `Option`, and `sql.decode(row)` reads one row; `sql.values(x)` is a struct's fields as parameters, in the order the struct declares them:
  ```
  struct User { id: Int, name: Str, age: Option[Int] }

  let users: List[User] = db.all(sql"SELECT id, name, age FROM users WHERE age > {30}")?
  db.exec(sql.raw("INSERT INTO users (id, name, age) VALUES (?, ?, ?)", sql.values(u)))?
  ```
  Each field reads the column of its name, or of its `@key` (`full_name: Str @key("full-name")`), so a query names the columns the struct has (`SELECT *` works when they match). A field is `Int`, a fixed-size integer (`Int8` to `Int32`, `UInt8` to `UInt64`: an integer column, its value in the type's range or `Err(Failed("sql: column `a` holds 128, but `R.a` is an `Int8`, from -128 to 127"))`; a `UInt64` is stored as the `Int` of the same bits, and reads back exactly), `Float` (an integer column reads as a float too), `Str`, `Bool` (stored as `0` or `1`), `Bytes`, or an `Option` of one of those, `None` for NULL. It can also be a type with `@encode` and `@decode` (section 19, json) whose representation is one of those types, or an `Option` of one: it is stored as its representation, and its `@decode` error is the field's, `Err(Failed("sql: column `id` for `Row.id`: expected `id-N`"))`. A representation that is not a column type is E0212 ("its field `p` is a `IntOrString`, represented as `json.Value`, which is not a column type"). A column the row does not have, NULL in a field that is not an `Option`, and a value of the wrong type are `Err(Failed(...))` naming the column and the field ("no column `full-name` for `Person.full_name`"): rows come from outside the program, so unlike `row.int(name)` this does not panic. As with `json.encode`, the compiler writes the conversion for each struct it is used with, so the struct must be known where the call is (E0212); a type that is not a struct, or a field of another type, is E0212 too.
- `db.transaction(|| { ...; Ok(v) })` runs the closure between `BEGIN` and `COMMIT`. If it returns `Err` or panics, the transaction is rolled back and the error (or the panic) goes on. Transactions do not nest: starting one inside another is an `Err`.
- `db.begin()` starts one that the program ends itself, for steps that do not fit in one closure. It gives an `sql.Tx`, which runs statements as a `Db` does (`tx.exec(q)`, `tx.all(q)`) and is a `@must_finish` value (section 4, Values that must be finished): a program that can leave it without `tx.commit()` or `tx.rollback()`, both `Result[(), IoError]`, does not compile. `errdefer tx.rollback()` after `begin` covers the ways out that fail. When `commit` returns `Err`, the transaction was rolled back, so it is over either way.
- `db.migrate(files)` runs the SQL files that the database has not had yet, `db.migrate(embed_dir("migrations"))?`, as `postgres`'s does (below). Programs that open the same file together take turns. `-- limen: no transaction` is for a `PRAGMA` that does nothing inside one, such as `foreign_keys`.
- `db.last_id()` is the rowid of the last row inserted through the connection, as a `Result[Int, IoError]`.
- SQLite stays inside the grants. `ATTACH` is turned off, and with it `VACUUM` (which attaches a temporary database; `VACUUM INTO` would write anywhere), so SQL cannot open other files. The database file is not opened through a symlink, and `open` refuses a database whose `-journal`, `-wal` or `-shm` file is a symlink out of the granted directory (or a broken one), since SQLite follows those. URI filenames and extensions are off (SQLite's defaults, which the module never changes), and temporary tables and sorts stay in memory (in a WebAssembly library, whose files are all its own, `open` leaves them to temporary files there). SQLite itself does not follow a link another process plants in place of a side file after the open: the next write fails with "unable to open database file" and the link's target is untouched. Nor does it write once the database's directory has been swapped for a link to another directory ("attempt to write a readonly database"), because it notices the database moved. One case is left: a process that can write both inside the granted directory and in a directory outside it on the same filesystem can hard-link the database into the outside directory and swap the database's directory for a link to it, and SQLite then creates its rollback journal outside the grant. The operating-system sandbox (Landlock, the macOS profile) refuses such a write outside the grant, so Limen leaves that case to it. SQLite writes its journal next to the database, inside the granted directory. A busy database is waited on for up to 5 seconds.
- A database in WAL mode keeps its `-wal` and `-shm` files after the last connection closes, on every platform, so a read-only `Fs` can still open it.
- A statement runs as one call into the runtime, on the blocking-call pool (section 9): it is prepared, bound, stepped through every row and finalized there, and the rows come back together. A slow query, or a wait of up to 5 seconds for a busy database, holds up only its own task, and a row costs no round trip between threads (a scan of 102,400 rows takes about 15 ms natively). Opening and closing run on the pool too. On a connection shared by tasks, SQLite runs one statement at a time; the others wait for it on the pool.
- A task cancelled during a query (a group deadline, `time.within`) stops it: the statement gives up at its next row, within a thousand of SQLite's instructions while it computes one, or within a millisecond while it waits for another connection's lock, and the task waits for that before it unwinds, so the connection is never used after the task let go and stays usable. An open transaction is rolled back. Only the cancelled task's statement stops: other tasks' statements on the same connection go on. A cancelled task whose statement is still waiting for the connection waits with it, and its statement stops as soon as it starts.

### postgres

Postgres through its wire protocol (version 3), written in Limen: no C library, and nothing to grant but the server's host (`--grant net=db.internal`).

```
use postgres

struct Todo { id: Int, title: Str, done: Bool }

fn main(root: Root) -> Result[(), IoError] {
    let db = postgres.connect(root.net, root.rand, "postgres://app:secret@db.internal/app")?
    db.exec(postgres"CREATE TABLE IF NOT EXISTS todos (id SERIAL PRIMARY KEY, title TEXT NOT NULL, done BOOLEAN NOT NULL DEFAULT false)")?
    db.exec(postgres"INSERT INTO todos (title) VALUES ({"write"})")?
    let todos: List[Todo] = db.all(postgres"SELECT id, title, done FROM todos WHERE id > {0}")?
    db.close()
}
```

- `postgres.connect(net, rand, address, weak_login = false)` connects and logs in. `address` is `postgres://user:password@host:port/database` (`postgresql://` too; percent-escapes in the parts are decoded); the port defaults to 5432 and the database to the user's name. Logging in takes SCRAM-SHA-256 (Postgres's default since 14), and the server must prove it knows the password too: a server that skips that step is refused. `Rand` gives SCRAM's nonce. MD5 and cleartext logins send what an impostor posing as the server could reuse or read, so they are refused unless the call asks for them with `weak_login: true` (on `pool` too). A refused login is `Err(Failed("postgres: password authentication failed for user \"app\" (28P01)"))`, the server's message and its SQLSTATE code, as every server error is, and the constraint's name when there is one (`(23505, users_name_key)`).
- `postgres.server_error(e: IoError) -> Option[postgres.ServerError]` is what the server said in an error, to act on: `code` (the SQLSTATE), `constraint` (`""` when the error is of none) and `message`; it may gain fields. `None` is an error of another kind, such as a lost connection:
  ```
  match db.exec(postgres"INSERT INTO users (name) VALUES ({name})") {
      Ok(_) => http.text(201, "made"),
      Err(e) => match postgres.server_error(e) {
          Some(s) if s.code == "23505" => http.text(409, "that name is taken"),
          _ => http.text(503, "try again later"),
      },
  }
  ```
- The connection is TLS, with the server's certificate checked against the address's host, unless the address says `?sslmode=disable`. Postgres asks for TLS inside the plain connection (an SSLRequest), and the client starts it with `conn.start_tls`; a server that does not offer TLS is an error saying to add `?sslmode=disable`. Every other `sslmode` (`require`, `verify-full`, `prefer`, ...) means TLS with the certificate checked, the only TLS Limen speaks.
- A statement is a `postgres.Query`, its `text` and its `params`, and the functions that run one take nothing else, as in `sql`. A tagged string writes one: `postgres"SELECT * FROM users WHERE name = {name} AND age > {age}"` is the text `SELECT * FROM users WHERE name = $1 AND age > $2` with the parameters `name` and `age`. The tag is the module's name, so it is `pg"..."` after `use postgres as pg`; a `sql"..."` query is SQLite's, and passing one here is E0201. A value can be an `Int`, `Float`, `Str`, `Bytes`, `Bool` (`true` or `false`), a `postgres.Value`, or an `Option` of one, NULL for `None`; another `postgres.Query` is spliced in, its text and its parameters, their numbers moved past the ones before it. `postgres.ident(name)` is a name quoted as an identifier. Text built at run time goes through `postgres.raw(text, params = [])`, where `$1`, `$2`, ... take `params` in order; when a raw query is spliced into another, a `$1` in a string, a quoted name, a comment or a dollar-quoted body is left alone, and a number it has no parameter for is a panic. Postgres works out a parameter's type from where it stands; where it cannot, or takes it for `text`, say it: `{n}::int`.
- `postgres.literal(s) -> Query` is the string `s` quoted for Postgres (`'it''s'`), to splice in where no parameter can stand: `ALTER ROLE`, `COMMENT ON` and the other statements that define things take none. `postgres.password_verifier(rand, password: secret.Secret[Str]) -> Str` is what the server keeps of a password for SCRAM-SHA-256, which `CREATE ROLE` and `ALTER ROLE` take in the password's place: `db.exec(postgres"ALTER ROLE {postgres.ident(user)} PASSWORD {postgres.literal(postgres.password_verifier(root.rand, password))}")` changes a password that neither the server nor its log sees.
- `exec(q)`, `query(q)`, `query_one(q)`, `all(q)`, `one(q)`, `transaction`, `begin` and `close` are as in `sql`. A COMMIT after a statement of the transaction failed, which Postgres answers by rolling back, is an `Err` from `tx.commit()` and `transaction`. `exec` without parameters goes as one simple query, so it may hold several statements separated by `;`; anything else is one statement, which goes as Parse, Bind, Execute and Sync, each value as text. `exec` returns the rows the statement changed, from the server's `INSERT 0 3`.
- `postgres.Value` has the same variants as `sql.Value`, `Null`, `Int`, `Float`, `Text` and `Blob`, and may gain others. A column reads by its type: `bool` as `Int(1)` or `Int(0)`, `smallint`, `integer`, `bigint` and `oid` as `Int`, `real` and `double precision` as `Float`, `bytea` as `Blob`, and everything else (`numeric`, `text`, `date`, `json`) as `Text`, the server's text for it. A `timestamptz` is `Text` as RFC 3339 has it, `2026-12-24T17:20:31.5Z`, with the offset of the connection's time zone when that is not UTC (`-03:00`), and a `timestamp`, which has none, `2026-12-24T17:20:31.5`; `infinity`, a year before 1 or after 9999, and a `DateStyle` other than ISO stay as the server writes them, and so does a time cast to `text`. A struct's `Bool` field goes as the text `true` or `false`, and a `Float` with as many digits as it takes to be read back as the same number.
- `postgres.decode(row)`, `db.all(q)`, `db.one(q)` and `postgres.values(x)` convert rows and structs as `sql`'s do: the compiler writes the conversion for each struct, and a row that does not fit is an `Err` naming the column and the field.
- A connection keeps the statements it ran parsed on the server (prepared), so that the next run of the same text sends the values and nothing to parse; the first costs no round trip more. This goes for `query`, `query_one`, `all` and `one`, which take one statement, and for `exec` with parameters; `exec` without any sends its text as it is, which may be several statements. The server keeps 256 for a connection and drops the oldest for the next, or as many as the address says, `?statement_cache_capacity=100` (the name `pgx` has for it), and none with 0. When a table that a kept statement reads gets other columns, the statement runs again without being kept, and the caller sees no error, except in a transaction, where the first one fails (`0A000`). A pooler that shares the server's connections between transactions has to know about prepared statements, as PgBouncer does since 1.21 with `max_prepared_statements`, which 1.24 turned on by default. Behind one that doesn't, a connection stops keeping statements once one is missing: that statement runs again, but in a transaction it fails (`26000`), so say `statement_cache_capacity=0` there.
- A `Db` is one connection, used by one task at a time: a statement is a request and its whole answer. `postgres.pool(net, rand, address, size, weak_login = false)` opens `size` connections (a `postgres.PoolSize`, `Int where 1..`, since `using` waits for one) and returns them in a `Chan[Db]`; `postgres.using(pool, |db| ...)` takes one, waiting while all are in use, runs the closure, and puts the connection back however the closure ends. A server shares the pool with every request. When a statement is cut short (its task was cancelled, the connection lost), what is left of its answer could be taken for the next one's, so every later statement on that `Db` is an `Err`, and so is one started while another task's is running. A connection that comes back to a pool cut short, or with a transaction still open, is closed, which rolls the transaction back, and `using` connects again when it is next wanted. It connects again too when the server closed the connection while it waited in the pool, as a restart does, which it sees without a round trip. A statement has no time limit of its own, since the module is not given a `Clock`: `time.within(clock, 5s, || postgres.using(pool, |db| ...))` is one for the wait for a connection and the statements together, and the connection it cuts short is replaced.
- **Many rows** go in fastest as one `COPY`, and come out so too. A `COPY` takes no parameters, so a value in one is a `postgres.literal`; `exec` and `query` refuse the ones that move data over the connection.
  - `db.copy_rows(target: Query, rows: Iter[Result[List[Value], IoError]]) -> Result[Int, IoError]` puts rows into a table and returns how many. `target` is the table and, unless each row has a value for all of them, its columns: `db.copy_rows(postgres"readings (sensor, at, value)", readings.iter().map(|r| Ok(postgres.values(r))))?`.
  - `db.copy_in(q, data: Iter[Result[Bytes, IoError]])` runs a `COPY ... FROM STDIN` with bytes in the format the statement says: `db.copy_in(postgres"COPY readings FROM STDIN (FORMAT csv, HEADER)", stream.chunks(root.fs, "readings.csv"))?`. The pieces may be of any size.
  - Both pull a row or a piece when they have sent the ones before, so the data need not fit in memory. All of it goes in or none: an `Err` in it ends the `COPY` and is the result, a panic while it is made leaves the connection usable, and what the server refuses names the line (`... in COPY readings, line 5001 (23505, readings_pkey)`).
  - `db.copy_out(q, write: fn(Bytes) -> Result[(), IoError])` runs a `COPY ... TO STDOUT`, gives its bytes to `write` a piece at a time, and returns the number of rows: `db.copy_out(postgres"COPY (SELECT * FROM readings) TO STDOUT (FORMAT csv, HEADER)", |piece| root.fs.append("readings.csv", piece.to_str()))?`. An `Err` of `write` is the result and closes the connection, since the server would go on sending; a pool replaces it. When the server fails on the way, `write` has had the rows before that.
- **Notifications.** `db.notify(channel, payload = "")` sends a message to everyone who listens on `channel`, in a transaction when it commits. The server takes a payload of less than 8000 bytes, so send the id of what is large. `postgres.listen(net, rand, address, channels, weak_login = false) -> Result[Listener, IoError]` opens a connection of its own that listens, and `listener.next()` waits for the next `postgres.Notification`: its `channel`, `payload` and the `pid` of the sender's connection (it may gain fields).
  ```
  let l = postgres.listen(root.net, root.rand, address, ["jobs"])?
  run_waiting_jobs(db)?
  while true {
      let n = l.next()?
      run_job(db, n.payload)?
  }
  ```
  - A channel's name is taken as it is written, of 1 to 63 bytes; SQL's `NOTIFY Jobs` without quotes sends to `jobs`.
  - Waiting can be given up, `time.within(clock, 30s, || l.next())`, and taken up again: no message is lost. One task at a time waits. `l.close()` ends it.
  - The server keeps no message for who is not connected. When the connection is lost `next` is an `Err`, and so is every later one: listen again, then look at the tables for what was missed, as after the first `listen`.
  - Listening needs a connection that stays with one of the server's, so Postgres itself or a pooler that keeps sessions (PgBouncer's `session` mode). `notify` works through any.
- `db.migrate(files: Map[Str, Bytes]) -> Result[List[Str], IoError]` brings the database's tables up to date when a program starts: `db.migrate(embed_dir("migrations"))?` runs the `.sql` files of that directory which this database has not had yet and returns their names. They run by the number their names start with, then by name (`2_a.sql` before `10_b.sql`); other files are left alone.
  - Each file runs in a transaction of its own that also writes its name, SHA-256 and time in the table `limen_migrations`, so it runs whole and once, or not at all: an error, which names the file, leaves the ones before it done. Copies of a program that start together take turns (an advisory lock, so connect to Postgres itself or to a pooler that keeps sessions).
  - A file that changed after it ran is an `Err`, and so is a new one that sorts before one that ran. Files the database has had and the program does not know are no error, since an older copy may start while a newer one runs.
  - A file whose first line is `-- limen: no transaction` runs outside one, which `CREATE INDEX CONCURRENTLY` asks for (alone in its file); one that fails halfway stays halfway, and runs again from its start the next time. A `COMMIT` or `ROLLBACK` in any other file is an `Err`.
  - There are no migrations back: write another file.
- `postgres.scratch(net, rand, address, |address| ..., weak_login = false)` is for tests: it makes an empty database with a new name on the server at `address`, gives the closure that database's address, and drops the database when the closure ends, also by a panic, closing what is still connected to it. The user must be allowed to make databases (`CREATEDB`), on Postgres 13 or later. What fails is a panic, so the test fails with the reason. A database that a killed test left behind (`limen_test_...`) is dropped by a call a day or more later.

### mysql

MySQL and MariaDB through their wire protocol, written in Limen: no C library, and nothing to grant but the server's host. It is used as `postgres` is, and what differs is below.

```
use mysql

struct Todo { id: Int, title: Str, done: Bool }

fn main(root: Root) -> Result[(), IoError] {
    let db = mysql.connect(root.net, root.rand, "mysql://app:secret@db.internal/app")?
    db.exec(mysql"CREATE TABLE IF NOT EXISTS todos (id BIGINT AUTO_INCREMENT PRIMARY KEY, title TEXT NOT NULL, done BOOLEAN NOT NULL DEFAULT false)")?
    db.exec(mysql"INSERT INTO todos (title) VALUES ({"write"})")?
    root.stdout.print("added {db.last_id()}")
    let todos: List[Todo] = db.all(mysql"SELECT id, title, done FROM todos WHERE id > {0}")?
    db.close()
}
```

- `mysql.connect(net, rand, address, weak_login = false)` connects and logs in. `address` is `mysql://user:password@host:port/database` (`mariadb://` too; percent-escapes in the parts are decoded); the port defaults to 3306, and without a database none is chosen. It takes MySQL 5.7 or later and MariaDB 10.11 or later, and the tests run against MySQL 8.4 and MariaDB 11.4.
- The connection is TLS, with the server's certificate checked against the address's host, unless the address says `?ssl-mode=disabled`; MySQL's other modes (`preferred`, `required`, `verify_ca`, `verify_identity`) all mean TLS with the certificate checked. The certificate a MySQL server makes for itself names no host, so it is refused: give the server one that does, and trust its CA with `net.trusting(ca)` or `SSL_CERT_FILE`.
- Three logins are known: `caching_sha2_password`, MySQL's since 8.0, `mysql_native_password`, the one before and still MariaDB's unless a user is given another, and `client_ed25519`, MariaDB's better one (`IDENTIFIED VIA ed25519`). None proves the server to the client, as SCRAM does; the certificate is what does. So without TLS a login that sends what an impostor could use is refused unless the call asks for it with `weak_login: true` (on `pool` too): `mysql_native_password`, and `caching_sha2_password` when the server does not have the password's hash at hand (a user's first login since it started) and asks for the password itself, which then goes under the RSA key the server gives. `client_ed25519` signs what the server sends and gives nothing away, so it needs neither. With TLS all are taken.
- A statement is a `mysql.Query`, written `mysql"SELECT * FROM users WHERE name = {name}"`: each value becomes a `?` and a parameter, of the types `postgres`'s tag takes (a `Bool` is `1` or `0`), another `mysql.Query` is spliced in, `mysql.ident(name)` is a name in backticks, and `mysql.raw(text, params = [])` is for text built at run time, each `?` taking the next parameter. With parameters a statement is prepared and then run (two round trips), so it must be exactly one, and one whose `?`s are not as many as its parameters is an `Err`. Without, it goes as text, and may be several separated by `;`.
- A connection keeps the last 64 statements it prepared, so that running one again takes one round trip. It keeps those that start with `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `REPLACE`, `WITH` or `SHOW`, are at most 16 KB long and have no `@` or `;` in them, one for each set of parameter types. MySQL 8 settles some types by the first value it sees, so one where a text goes where MySQL expects a number or a date (`WHERE created > {"2026-01-02"}`) is prepared each time there, though not on MariaDB. Any other statement (`USE`, `SET`, `CALL`, a change of schema) makes the connection forget them all, since it may change what they mean, and one the server asks to have prepared again is, without the program seeing it. Nothing needs setting; a server allows 16382 prepared statements in all (`max_prepared_stmt_count`), and a connection that meets the limit closes its own and tries again.
- `exec(q)`, `query(q)`, `query_one(q)`, `all(q)`, `one(q)`, `transaction`, `begin` and `close` are as in `sql`. `exec` returns the rows the statement changed, as MySQL counts them: an UPDATE that leaves a row as it was does not count it. `db.last_id()` is the AUTO_INCREMENT value of the last insert through the connection, an `Int` (the first one, for an INSERT of many rows; 0 before any). The rows of a procedure with several results, or of several statements, come one after another, each with its own `columns`. A server's error is `Err(Failed("mysql: Duplicate entry '1' for key 'todos.PRIMARY' (1062, 23000)"))`, its message, number and SQLSTATE; `mysql.server_error(e) -> Option[mysql.ServerError]` gives them as `message`, `number` and `code` (`""` when the server gave none), and `None` for an error of another kind. There is no `migrate`: a change of schema commits in MySQL, so a file could not run whole or not at all.
- `mysql.Value` has the variants of `sql.Value` and `Unsigned(UInt64)`, for a `BIGINT UNSIGNED` past the largest `Int` (a smaller one is an `Int`), and may gain others. The integer types, `BIT` and `YEAR` read as `Int`, `BOOLEAN`, which is a `TINYINT`, as `Int(1)` or `Int(0)`, `FLOAT` and `DOUBLE` as `Float`, `BINARY`, `VARBINARY` and the `BLOB`s as `Blob`, and everything else (`DECIMAL`, `TEXT`, dates, `JSON`, `ENUM`) as `Text`, the server's text for it. A `UInt64` field reads and writes a `BIGINT UNSIGNED` exactly. MySQL writes a `FLOAT` with 6 digits in a query without parameters; ask for a `DOUBLE` where that is not enough. Text is `utf8mb4` both ways.
- `mysql.decode(row)`, `db.all(q)`, `db.one(q)` and `mysql.values(x)` convert rows and structs as `sql`'s do.
- Transactions do not nest: starting one inside another is an `Err` (MySQL would commit the first). Statements that change a schema (`CREATE TABLE`) commit the open transaction, as they always do in MySQL.
- A `Db` is one connection, used by one task at a time. When a statement is cut short (its task was cancelled, the network failed), what is left of its answer could be taken for the next one's, so every later statement on that connection is an `Err`; so is one started while another task's is running.
- `mysql.pool(net, rand, address, size, weak_login = false)` opens `size` connections (a `mysql.PoolSize`, `Int where 1..`) and returns them in a `Chan[Db]`; `mysql.using(pool, |db| ...)` lends one, waiting while all are in use. MySQL closes a connection that is idle for `wait_timeout` (8 hours, or less where someone set it so), so `using` connects again when the server closed a connection while it waited in the pool, which it sees without a round trip. A connection that comes back cut short, or with a transaction still open, is closed, which rolls the transaction back, and replaced when next wanted.
- `LOAD DATA LOCAL`, by which a server asks the client for a file, is never answered.

### Queries checked against the tables

Each query can be checked against the database's tables when the program is checked or built, with no database running. It is off until limen.toml says where the SQL that makes the tables is:

```
[sql]
postgres = "migrations"
```

- `postgres`, `mysql` and `sqlite` are for the modules `postgres`, `mysql` and `sql`. Each is a directory, whose .sql files are read in the order of their names, as `db.migrate` runs them (without those that end in `.down.sql`), or one .sql file with the whole schema, as `pg_dump --schema-only`, `mysqldump --no-data` and `.schema` of `sqlite3` write it. The path is relative to limen.toml, in the package's directory or under one of `[embed] roots`. One that is not there, or holds no .sql files, is E0321. Changing one of the files has the program checked again.
- Checked is every tagged query, `postgres"..."`, `mysql"..."` and `sql"..."`, in the program's own modules and its tests, by `limen check`, `build`, `run` and `test`, in the editor and by `limen mcp`. What a dependency asks its database is not.
- These are E0172, each shown at its place in the query, with a suggestion where a name is close:
  - a table or a column that is not there, or a column that two tables have;
  - a parameter of another type than the column it is compared with or stored in: an `Int` goes with an integer column, and with a `REAL` or a `NUMERIC` one; a `Float` with those two; a `Str` with text, and with a `NUMERIC`, a date, JSON, a UUID and the other types that are written as text; `Bytes` with `BYTEA` or `BLOB`; a `Bool` with `BOOLEAN`. That is stricter than a database that converts (`WHERE id = {"12"}` is right for MySQL): parse the text first, so that what is no number is found in the program;
  - an `Option` stored in a column that is `NOT NULL`, or `NULL` itself;
  - an `INSERT` that leaves out a column that is `NOT NULL` without a default, that has more or fewer values than columns, or that writes a generated column;
  - a value inside quotes (`'%{word}%'`) or a comment, which is no parameter, and one where the name of a table or a column goes;
  - for `db.all` and `db.one`, a field of the struct that no column of the query is for, one that its column's type cannot be read into, and one that is no `Option` where the column can be NULL. The query's own conditions count: after `WHERE name IS NOT NULL` the column `name` is not NULL, and the right side of a `LEFT JOIN` can be.
- What the check does not know it takes to be right: a function and what it gives, a table made by `CREATE TABLE ... AS`, a part of a query that is spliced in, the columns of a table that the file's own code makes (`CREATE TEMP TABLE`). It does not look at the names given to `row.int("n")`, at a struct when the query was put in a variable first, at two columns compared with each other, or at what `GROUP BY` leaves out, so the tests of a program should still run its queries.
- W0007 is a query that it cannot read: a mistake in the SQL, or something only that database has. One that is right can be written with `postgres.raw`, `mysql.raw` or `sql.raw`, which are never checked, as can one on a table that is made elsewhere.

### kube

A client for the Kubernetes API, written in Limen over `http` and `json`, for an operator running in a pod, outside the cluster from a kubeconfig, or through `kubectl proxy`.

```
use kube

// --grant fs=/var/run/secrets/kubernetes.io/serviceaccount:ro: root.fs is that directory
let sa = root.fs.read_only()
let mut k = kube.in_cluster(sa, root.env, root.net)?
let (code, sites) = k.list("/apis/limen.dev/v1/staticsites")?
k.apply("/api/v1/namespaces/{k.namespace()}/configmaps/x", "limen-operator", body)?
k.watch("/apis/limen.dev/v1/staticsites", version, |line| ...)?
```

- `kube.in_cluster(fs, env, net) -> Result[Client, IoError]` is the client of a program in a pod. `fs` is the service account directory the kubelet mounts, from which it reads `token`, `ca.crt` and `namespace`; `env` gives the API server's address, `KUBERNETES_SERVICE_HOST` and `KUBERNETES_SERVICE_PORT` (an IPv6 host is put in brackets, `[fd00::1]:443`). The client holds `net` narrowed to that address with `only`, and trusting only `ca.crt` (`Net.trusting`), over `https://`. A variable that is not set or not granted is `Err(Failed("kube: KUBERNETES_SERVICE_HOST is not set"))`; a file that cannot be read, or a `ca.crt` that is not a certificate, is an `Err` naming it, its message starting `kube: the service account's token: ` and going on with the `Fs` or `Net.trusting` error. A pod needs `--grant fs=/var/run/secrets/kubernetes.io/serviceaccount:ro`, `--grant env=KUBERNETES_SERVICE_HOST`, `--grant env=KUBERNETES_SERVICE_PORT` and `--grant net=HOST:PORT`, which for an IPv6 host may be written bare, `fd00::1:443`, or in brackets.
- `kube.from_config(fs, path, context, net, proxy: "") -> Result[Client, IoError]` is the client of a program outside the cluster, from the kubeconfig at `path` in `fs`, a grant to its directory (`--grant fs=$HOME/.kube:ro` and `path` `"config"`). `context` `""` is the file's `current-context`. The file is read with `yaml.decode` (a byte order mark and `\r\n` line ends are fine). From the context it takes `cluster`, `user` and `namespace` (`"default"` when it has none); from the cluster `server`, an `https://` URL whose host and port (443 when it names none, an IPv6 host in brackets) the client's `Net` is narrowed to with `only`, and whose path, if any, goes before every request's; and the certificate authority, `certificate-authority-data` (base64 PEM, which may be wrapped over several lines) or `certificate-authority` (a file; the data wins when both are given), which the `Net` trusts alone (`Net.trusting`), the system's trust when there is neither. The user's credentials are a client certificate and key, each as `client-certificate-data`/`client-key-data` or the file forms `client-certificate`/`client-key` (the two may mix forms, and one without the other is an error), which the `Net` presents (`Net.presenting`), and a token, sent as `Authorization: Bearer`: `token`, else `tokenFile`, whose text without surrounding whitespace is the token; the file is read again before a request once its modified time has moved on, and after a `401`, which sends the request once more with what it read (a projected token rotates), as `in_cluster` reads the service account's `token`. A user may have both, and then both are used, as kubectl does. A context without a user sends no credentials. Files the kubeconfig names are read through `fs` relative to the kubeconfig's directory. Refused, each with an `Err(Failed("kube: ..."))` saying what to do: an absolute path in the file, `"kube: the kubeconfig names an absolute path (`/etc/ca.crt`); write it inline with `kubectl config view --raw --flatten --minify`"`; `insecure-skip-tls-verify: true`; a user with an `auth-provider` (removed from Kubernetes); a user whose token would come from an `exec` plugin, `"kube: user `u` gets its token from `aws`; use kube.from_config_exec with an Exec granted for it"` (a user with a `token` or `tokenFile` as well uses that, and the plugin is not run); a context, cluster or user the file does not have; a `server` that is not an `https://` URL; data that is not base64 and certificates `trusting` or `presenting` refuses, with their errors. A `token` does not change: with one, a `401` is returned as it is. A cluster with a `proxy-url` is reached through that proxy (`http.proxy`), and one without through `proxy` when that is not `""`, which is where a program that follows `HTTPS_PROXY`, as kubectl does, puts it; the client's `Net` is then narrowed to the proxy's address, which has to be granted, and not to the server's.
- `kube.from_config_exec(fs, path, context, net, exec, clock, env = None, proxy: "") -> Result[ExecClient, IoError]` is `from_config`, and a user whose token comes from an exec plugin (EKS's `aws eks get-token`, GKE's `gke-gcloud-auth-plugin`), `exec: { command, args, apiVersion }`, gets it by running `exec.run(command, args)`, so `exec` needs the plugin granted, `--grant exec=aws` (narrowed with arguments if you like: the kubeconfig that `aws eks update-kubeconfig` writes runs `aws --region REGION eks get-token ...`, so `--grant 'exec=aws --region eu-west-1 eks get-token'`). A real plugin needs the environment and the files it reads granted too, since it runs in the program's sandbox (section 9): `--grant fs=$HOME/.kube:ro --grant folder=aws=$HOME/.aws --grant net=HOST:PORT --grant 'exec=aws --region eu-west-1 eks get-token' --grant env=HOME --grant env=AWS_PROFILE` for EKS, and `--grant fs=$HOME/.kube:ro --grant folder=gcloud=$HOME/.config/gcloud --grant net=HOST:PORT --grant exec=gke-gcloud-auth-plugin --grant env=HOME` for GKE. There is one `fs`, the last; what else the plugin reads is a `folder`, whose name the program need not know. The folders are without `:ro` because `aws` keeps the login of a role or of single sign-on there, and `gcloud` its tokens; keys in `~/.aws/credentials` need no more than `:ro`. The plugin's stdout is an `ExecCredential` of `client.authentication.k8s.io/v1` or `v1beta1` (the kubeconfig's `apiVersion`, when it names one, which must be one of these, and the credential's must match it): `status.token` is sent as the bearer token, and `status.clientCertificateData` and `status.clientKeyData` (PEM), when given, are presented; it must give a token or a certificate and its key. `status.expirationTimestamp` (RFC 3339), when given, is kept, and `clock` tells when it has passed: before each request the client runs the plugin again once it is past or less than 60 s away, and uses what it gives. Without one the plugin runs once, when the client is made. After a `401` the client runs the plugin again and sends the request once more, returning that answer. The fresh credential is kept in the client (below) and used until it expires or a `401` comes, so the plugin runs once per credential, not once per request. The copies of a client share it: when several tasks need a new one at once, one runs the plugin, and the others wait for what it gives. The plugin's environment is what `Exec` gives a child (`PATH` and the variables granted with `--grant env=`), and its working directory is the program's; `exec.env` entries in the kubeconfig (`aws eks update-kubeconfig --profile NAME` writes one for `AWS_PROFILE`) set nothing, but with `env: Some(root.env)` they are compared: when the program has each of those variables, granted and with that value, all is well, and otherwise it is refused, `"kube: user `u`'s exec plugin needs `AWS_PROFILE` set as the kubeconfig does, and Limen passes on only what the program has: start the program with each as it is there, and with --grant env=AWS_PROFILE"`. Without `env` any entry is refused. A plugin that exits with a non-zero status is `Err(Failed("kube: the exec plugin `aws` exited with 1: ..."))`, and stdout that is not an ExecCredential `Err(Failed("kube: the exec plugin `aws` printed no ExecCredential (...): ..."))`, each ending with the first line of its stderr that is not blank, if any (its first 200 bytes and `...` when longer); an `Exec` that does not grant it gives `Err(Denied("kube: the exec plugin `aws`: exec: `aws` is not granted"))`. These come from `from_config_exec`, or from the request that ran the plugin again. A fresh credential replaces the one before it entirely: a client certificate the plugin gave before is not kept when it later gives only a token. The result is a `kube.ExecClient`, not a `Client`: it has the same methods (`namespace()`, and the request methods below, `mut self` too) and holds a `Client`, which it hands each fresh credential before sending through it, and the plugin with its `Exec` and `Clock`. Keeping those out of `Client` keeps a `Client`'s authority what it was: a function or dependency taking a `kube.Client` takes `Net` and `Fs` (section 9), and only one taking a `kube.ExecClient` also takes `Exec` and `Clock` (its `caps` must name `exec` and `clock`).
- `k.lend(report, body: fn(kube.Client) -> T) -> T`, of an `ExecClient`, runs `body` with a plain `Client` that signs in as `k` does, and gives what it gives. That `Client` holds no `Exec`: a task beside `body` runs the plugin, 2 minutes before each credential expires (every 10 s when that fails, which `report: fn(Str)` is told, or when a credential is good for less than that) and after a `401`, which sends the request once more. So the same code runs in a pod and from any kubeconfig, and starts no program itself:

  ```
  let run = |k: kube.Client| k.operate(watches, clock, rand, stop, log, sync, lease: lease)
  match env.get("KUBERNETES_SERVICE_HOST") {
      Some(_) => run(kube.in_cluster(fs, env, net)?)?,
      None => (kube.from_config_exec(fs, "config", "", net, exec, clock, env: Some(env))?).lend(log, run)?,
  }
  ```

  The `Client` is for `body`. One kept for longer goes on with the last credential, and a `401` is then an `Err`. A kubeconfig without a plugin works too.
- `kube.proxy(net, base) -> Client` is the same client over a plain URL that needs no token, such as `kubectl proxy`'s `http://127.0.0.1:8001`, for development and tests. It sends no `Authorization`, and its `namespace()` is `"default"`.
- `k.namespace()` is the namespace from the service account, without surrounding whitespace, or the kubeconfig context's.
- `get(path)`, `list(path)` and `delete(path)` send `GET`, `GET` and `DELETE` to `path`, which starts with `/` and may have a query. `delete(path, uid: Some(id))` deletes that very object: it sends a `DeleteOptions` whose precondition is the uid, and the server answers 409 when the object there has another (it was deleted and made again). `create(path, manager, body)` sends `POST` to a collection's `path` with `body` as JSON and `fieldManager=MANAGER` added to the query; the server answers 409 when the name is taken, where `apply` would change the object there. `apply(path, manager, body)` is server-side apply: `PATCH` with `Content-Type: application/apply-patch+yaml`, `body` as JSON, and `fieldManager=MANAGER&force=true` added to the query (`MANAGER` percent-encoded), so the fields `body` sets become the manager's, a change made to them by hand is put back, and fields it does not set are left alone. `replace(path, manager, body)` sends `PUT` to the object's `path` with `body` as JSON and `fieldManager=MANAGER` added to the query: with `metadata.resourceVersion` in `body` the server replaces only that version, and answers 409 when the object has changed since, so the caller reads it again and decides again. `patch(path, manager, body)` sends `body` as a merge patch (`application/merge-patch+json`) with `fieldManager=MANAGER` added to the query: a member of `body` replaces the object's, `null` removes it, a list is replaced whole, and with `metadata.resourceVersion` in `body` the server answers 409 when the object has changed since. `patch_status(path, body)` sends one to `PATH/status`. Each returns `Result[(Int, json.Value), IoError]`.
- Over `https://` a client keeps its connections open for the next requests (an `http.Client`), so only the first one waits for the TLS handshake; `watch` and `lines` have a connection of their own.
- Every request but `lines` says `Accept: application/json` and, in a pod or with a kubeconfig token (an exec plugin's included), `Authorization: Bearer TOKEN`. Every answer is `Ok((status, value))`, an error status included: a 404 or a 409 comes back as `Ok` with the server's `kind: Status` object as the value, for the caller to act on. An empty body is `json.Null`. `Err` is for what got no answer (the connection, TLS) and for a body that is not JSON, `Err(Failed("kube: GET /path: the answer (502) is not JSON: ..."))` with the first 200 bytes of it.
- `watch(path, resource_version, f) -> Result[kube.Watch, IoError]` sends `GET` with `watch=1&resourceVersion=V&allowWatchBookmarks=true` added to the query (no `resourceVersion` when it is `""`: from now) and passes each event line, `{"type": "ADDED", "object": {...}}`, to `f: fn(Str) -> Bool` as it arrives, as `http.request_lines` does, until `f` returns `false` or the API server ends the watch. BOOKMARK events reach `f` too. It returns a `kube.Watch`, with `status`, `resource_version` and `message`. `resource_version` is the last `object.metadata.resourceVersion` it saw, from an event or a BOOKMARK, including the event `f` stopped at (the `resource_version` given when none came), so a loop that resumes a watch takes it from there and needs no `Shared`: `let w = k.watch(path, version, f)?` then `version = w.resource_version`. `status` is the HTTP status, and an error status (410 Gone, for a version too old) sends nothing to `f`. An `ERROR` event in a 200 stream ends the watch the same way: it is not passed to `f`, nothing after it is read, and `status` is the `code` of its Status object (500 when it has none), so the API server's in-stream 410 is `status == 410` like the other; then list again and watch from the list's `metadata.resourceVersion`. `message` is the Status object's `message` for an error status or an `ERROR` event, `""` otherwise. This is a breaking change made before 1.0: `watch` returned only the status, `Result[Int, IoError]`, and passed `ERROR` events to `f`.
- `lines(path, f) -> Result[(Int, Str), IoError]` sends `GET` for an answer that is text, such as a pod's log (`/api/v1/namespaces/NS/pods/POD/log?container=C&tailLines=100&follow=true`), and passes each line to `f: fn(Str) -> Bool` as it arrives, without its line break, until `f` returns `false` or the answer ends. It returns the HTTP status and `""`; an error status sends nothing to `f` and comes with its Status object's `message`, or the first line of a body that is not one. It says `Accept: application/json, */*`.
- **In a pod.** These go through the API server over a WebSocket, as `kubectl exec` and `kubectl port-forward` do. They need `get` and `create` of `pods/exec` or `pods/portforward` in the role (Kubernetes 1.35 asks for `create`, earlier ones for `get`), and Kubernetes 1.30 or later for a command that is given input. `namespace` is `""` for the client's own, and `rand` makes the WebSocket's masking keys. Each `Result`'s error is a `kube.Error`: `Refused(404, ...)` for a pod that is not there.
  - `k.exec(namespace, pod, command, rand, container = "", input = "") -> Result[ProcessOutput, kube.Error]` runs `command: List[Str]`, a program and its arguments, in a pod, gives it `input` to read, and waits for its end: its exit code, and all it wrote to stdout and stderr (the last 1 MB of that). No shell reads the command; write `["sh", "-c", "..."]` for one. An exit code other than 0 is `Ok`; a program that is not in the container is an `Err`. It takes as long as the command does, and `time.within` gives up earlier. The cluster does not end a command that nobody waits for any more.

    ```
    let out = k.exec("shop", "db-0", ["pg_dump", "orders"], root.rand)?
    if out.code != 0 {
        return Err(Failed(out.stderr))
    }
    ```
  - `k.start(namespace, pod, command, rand, container = "", terminal = false) -> Result[kube.Running, kube.Error]` gives the command while it runs, with the methods of a `Process` (section 10): `p.write(text)`, `p.read()` (the next piece of stdout as soon as there is one, `""` at the end), `p.close_input()`, `p.wait()` and `p.stop()`, which leaves it. `read` and `wait` take `mut self`; another task may write with its own copy. With `terminal` it runs in a terminal, whose size `p.resize(columns, rows)` says, and what it writes to stderr comes with its stdout.
  - `k.connect(namespace, pod, port, rand) -> Result[kube.Connection, kube.Error]` connects to a port of a pod, which may listen on `127.0.0.1` alone: `c.read()` (`mut self`), `c.write(data)` and `c.close()`, as a `Conn` has them. When nothing listens there, the first `read` is the `Err` that says so.
  - `k.forward(listener, namespace, pod, port, clock, rand, stop, report) -> Result[(), IoError]` passes each connection of `listener` on to a port of a pod, as `kubectl port-forward` does, until `stop` closes; then it closes those that are open. `report: fn(Str)` is told of each that fails, and the next one is tried again. A client that ends its side and still waits for an answer is cut off once the pod has said nothing for 5 s, since this way to a pod cannot say that a side has ended.

    ```
    let l = root.listen.on("127.0.0.1:5432")?      // --grant listen=127.0.0.1:5432
    k.forward(l, "shop", "db-0", 5432, root.clock, root.rand, root.signals.stop_requested(), |line| root.stderr.print(line))?
    ```
- The token: the kubelet rewrites it as it rotates (about hourly). Before each request the client compares the token file's `modified_ms` (`Fs.info`) with the token it read and reads the file again when it is newer, so it needs no `Clock`, and keeps what it read. After a `401` it reads the token again, keeps it, and sends the request once more, and returns that answer, a second `401` included.
- The request methods (`get`, `list`, `list_all`, `create`, `delete`, `apply`, `replace`, `patch`, `patch_status`, `watch`, `lines`, `exec`, `start`, `connect`, `follow`, `lead` and `step_down`, the typed calls, and a `Client`'s `wait_to_lead` and `keep_leading`) take `mut self`, so a client is declared `let mut k = ...` (or passed as a `mut` parameter, `fn sync(mut k: kube.Client)` called `sync(mut k)`): the credentials a request fetches again (a rotated token; for an `ExecClient`, the plugin's fresh credential) are kept in the client for the next one. This is a breaking change made before 1.0: they took `self` until the kubeconfig support came. `namespace()` takes `self`.
- `list_all(path, page = 500)` reads a collection page by page, sending `limit=PAGE` and then each answer's `metadata.continue` as `continue=TOKEN` until a page has none, and returns `Ok((200, list))`: the first page's object with every page's `items` and `metadata.continue` set to `""`, its `metadata.resourceVersion` the version the whole list was read at. An error status is returned as it is, `Ok((code, status))`. When a continue token has expired (410 on a page after the first), the list is read again from the start, and after three such tries it is `Err(Failed("kube: GET PATH: the list changed faster than it could be read (410 three times)"))`.
- `k.follow(mut cursor, f: fn(kube.Change) -> Bool) -> Result[(), IoError]` keeps a program in step with a collection, as client-go's reflector does. `kube.cursor(path, page = 500)` is where it is in the collection at `path` (which may have a `labelSelector` or `fieldSelector`), and `cursor.version()` the resourceVersion it has seen up to, `""` before the first list. With no version it lists the collection with `list_all` and hands `f` a `kube.Listed(items)` with every object; then it watches from that version and hands `f` each `kube.Added(object)`, `kube.Modified(object)` and `kube.Deleted(object)` as it arrives (BOOKMARKs only move the version). A watch the API server ends is started again from the last version seen; a version too old (410 Gone, as a status or an `ERROR` event) lists again, and `f` gets a new `Listed`. It returns `Ok(())` when `f` returns `false`. A request that fails, or another error status (`Err(Failed("kube: watch PATH: 500 MESSAGE"))`, `"kube: GET PATH: 403 MESSAGE"` for a list), is an `Err`, and the cursor keeps the version of the last change handed to `f`, so calling `follow` again with it resumes the watch without listing again; the caller waits a little first. `k.keep_following(mut cursor, clock, rand, report, f, base_ms = 1s, max_ms = 30s)` is the loop around it: a request that fails is told to `report: fn(Str)` (`watch PATH: MESSAGE; again in 743 ms`) and `follow` goes on from where it was after a wait, `base_ms` at most, doubled for each failure in a row up to `max_ms`, and picked with `rand` between half of that and all of it, so that programs cut off together do not come back at once. A watch that stood for longer than `max_ms` before it failed starts the backoff over. It returns once `f` returns `false`. `kube.Change` may gain variants. `ExecClient` has the same `list_all`, `follow` and `keep_following`.
- `k.tables() -> kube.Client` is the same client asking for rows rather than objects, as `kubectl get` does: `get`, `list` and `watch` then answer with a `Table` (`meta.k8s.io/v1`). Its `columnDefinitions` are the columns that `kubectl get` shows, those that a custom resource's definition names among them, and each of its `rows` has the `cells` and, in `object`, the object's metadata. A watch's events hold a `Table` with one row, and only the first names the columns. A kind that has no rows of its own comes as it is. `kube.fake` answers with objects all the same. An `ExecClient` has no `tables`: call it on the client that `lend` hands over.
- Leader election: replicas of one program take turns through a Lease (`coordination.k8s.io/v1`), and only the one holding it acts. `kube.lease(namespace, name, identity, duration_ms = 15s) -> kube.Lease` is one replica's view of the Lease `name` in `namespace`; `identity` names the replica and must differ between replicas (in a pod its name, from the downward API: `env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]` and `--grant env=POD_NAME`). `duration_ms` is rounded down to whole seconds, at least one. `k.lead(mut lease, now_ms) -> Result[Bool, IoError]`, where `now_ms` is the caller's clock (`clock.now_ms()`), reads the Lease and then: makes it with `create` when it is not there (404), held by `identity`; renews it with `replace` when `identity` holds it, keeping its `acquireTime` and `leaseTransitions`; takes it over with `replace` when it has no holder, or when its holder's time is up, setting `acquireTime` to now and adding one to `leaseTransitions`; and otherwise writes nothing. Every write sends the `resourceVersion` it read and `fieldManager=limen-leader-election`, sets `renewTime` to now and `leaseDurationSeconds` to the lease's, and writes the times as MicroTime (`2026-01-01T00:00:00.000000Z`). It returns `true` when the write succeeded, so this replica holds the lease now; `false` when another replica holds it, or wrote it first (the server's 409). The holder's time is up once the Lease has gone its `leaseDurationSeconds` (the lease's own when the object gives none) without being seen to change, judged on the caller's clock from when this `Lease` value last saw its spec change, as client-go does: replicas whose clocks disagree still take over only after the holder has stopped renewing, and a replica's first read starts the count, so a replica that has just started waits a whole duration before taking over a lease that is held. Any other error status, such as a 403 when the service account may not `get`, `create` or `update` leases, is `Err(Failed("kube: lease NS/NAME: GET answered 403: MESSAGE"))` (`POST` or `PUT` for a write). `k.step_down(mut lease, now_ms) -> Result[(), IoError]` gives the lease up when the last `lead` won it: it replaces the Lease with no holder and a duration of one second, so the next replica's `lead` takes it at once instead of after the duration; a 409 or 404 is `Ok`, since another replica has it already, and when this replica did not hold it nothing is sent. `lease.leading()` is whether the last `lead` won the lease (a 409 or `step_down` makes it `false`), `lease.holder()` who held it when last read (`""` for no one), `lease.identity()` the replica's identity and `lease.transitions()` its `leaseTransitions`. A leader calls `lead` every few seconds, a third of the duration or less, and stops what only the leader does when it returns `false`, or when it has returned `Err` for long enough that another replica may have taken over; `examples/site_operator.lmn` renews every 2 s and exits with an error after 10 s without a renewal, so Kubernetes restarts it as a follower. `ExecClient` has the same `lead` and `step_down`. The module takes no `Clock` for this: the time is the caller's.
- `k.wait_to_lead(mut lease, clock, stop, report) -> Bool` and `k.keep_leading(mut lease, clock, stop, report) -> Result[(), IoError]` are the two loops around `lead`. The first tries to lead every 2/15 of the lease's duration (2 s of 15 s) and returns `true` once it does, or `false` when `stop` closed first; `report: fn(Str)` is told who leads, each time that changes, and what went wrong with a try. The second renews the lease as often until `stop` closes, then gives it up (`step_down`), says so to `report` and returns `Ok(())`. It returns `Err` when the lease is lost: another replica has it, or it was not renewed for 2/3 of its duration (10 s of 15 s), whether the API server refused or never answered, which leaves the last third to stop what only the leader does before another replica can start it. Both give up on a request that is not answered: `lead` by itself, as every other request of a client, waits for the answer as long as the connection stands, and one cut without a word stands for up to three minutes (section 10), so a program that calls `lead` itself needs `time.within` around it. Run `keep_leading` beside the work and stop the work when it ends: a `supervisor.OneForAll` with `max_restarts: 0` whose first child it is, so that it gives the lease up last (`examples/site_operator.lmn`, `examples/database_operator`). `ExecClient` has both too. While they run, its exec plugin is run again ahead of time, as `lend` does, beside the renewals: a renewal has seconds, and a plugin may take longer.
- Finalizers, for an object that stands for something outside the cluster: with one on it, a deleted object stays, marked, until the finalizer is taken off. `kube.deleting(object) -> Bool` is whether it is so marked (`metadata.deletionTimestamp`), `kube.has_finalizer(object, name) -> Bool` whether it has the finalizer `name`, and `kube.with_finalizer(object, name)` and `kube.without_finalizer(object, name)` are the bodies for `patch` that put it on and take it off. They keep the finalizers of others, and name the object's `uid` and the `resourceVersion` read, so the server answers 409 when it has changed since, for the caller to read it again.
- A work queue, as client-go's and controller-runtime's: `kube.work(clock, keys, stop, workers, f: fn(Str, Int) -> kube.Outcome, base_ms = 1s, max_ms = 5min)` reconciles the keys (`"namespace/name"`) that arrive on the channel `keys`, with `workers` tasks (a `kube.Workers`, `Int where 1..`) calling `f(key, retries)`. A key already waiting is not taken again, so a burst of changes is one call; the keys waiting on `keys` are taken in before any goes to a worker. A key under way goes to no other worker; arriving meanwhile, it goes again once that call ends. `f` says what came of it: `kube.Synced` (in sync: its backoff starts over), `kube.Retry` (it failed: again after `base_ms`, doubled for each retry since it was last in sync, up to `max_ms`; `retries` counts them) or `kube.RequeueAfter(ms)` (again once `ms`, an `Int[ms]`, has passed, backoff reset). A panic in `f` is a `Retry` too, after a line on stderr, `kube: default/hello: panicked: index 3 is out of range for a list of length 3 (main.lmn:21:14)`: one object that breaks `f` takes no worker away from the others. A key has one time to go again at most: `Synced` clears it, `Retry` and `RequeueAfter` set it, and a key that arrived during the call goes at once instead. `work` returns once `stop` closes (or gives a value), after the calls under way end, or once `keys` closes and every key, retries and requeues included, is through. It runs in the caller's task, holding the queue, so a channel is all the other tasks touch; its workers are an `interleaved` group (section 10), so what `f` prints goes out at once: a watcher sends keys (`examples/site_operator.lmn` gets them from `send_keys`: a StaticSite's own, or that of the site an object belongs to), and `f` syncs one key, answering `RequeueAfter(1min)` when in sync, so each site is looked at again every minute.
- Tasks can share a client by each taking its own copy, `g.go(|| { let mut mine = k; ... })`. The copies share the connections kept open. Each copy of a `Client` reads a token file again for itself when that changes; the copies of an `ExecClient` share what its plugin gave.
- The typed calls take and give structs in place of paths and `json.Value`. `kube.Collection[T]` says where the objects of one kind are and what type they have. The `k8s` package has one for each kind, named as in the API's paths (`k8s.deployments("shop")`, `k8s.nodes()`), `limen gen` writes one for each custom resource, and `kube.collection(api, kind, plural, namespaced, namespace, decode, encode)` makes one by hand: `kube.collection("limen.dev/v1", "Site", "sites", true, "", |v| json.from_value(v), |x| json.to_value(x))`. With the namespace `""` it is the objects of all namespaces; then `read` needs a kind that is in none, and the calls that take an object use the object's own `metadata.namespace`. `c.labelled("app=web,tier!=cache")` narrows it to the objects with these labels, for `all` and `send_keys`, and `c.path()` is its path, for the calls that take one.
- On a `Client` or an `ExecClient`, where `c` is a `Collection[T]` and `manager` the name of who writes the fields (server-side apply's field manager), and each `Result`'s error is a `kube.Error`:

  | Call | Meaning |
  | --- | --- |
  | `k.read(c, name) -> Option[T]` | the object, or `None` when it is not there |
  | `k.all(c, owner: Option[kube.Owner] = None) -> List[T]` | every one, read page by page as `list_all` does; with an `owner`, those with an owner reference to it |
  | `k.put(c, manager, x, owner: Option[kube.Owner] = None) -> T` | make it as `x` says, by server-side apply, and give it as it is then. With `owner: Some(kube.owner(parents, parent))`, where `parent` is an object as read, it gets an owner reference to it, so Kubernetes deletes it with its owner; and when an object of that name is there and does not belong to `parent`, it is left alone and the call fails with `NotOwned`, at the cost of one `get` more |
  | `k.add(c, manager, x) -> T` | create it: `Refused(409, ...)` when the name is taken. With `metadata.generateName` the server makes the name |
  | `k.put_status(c, manager, x) -> ()` | write the status of `x` and nothing else, by server-side apply to `/status`: a field written so before and not in `x` now is removed |
  | `k.remove(c, x) -> Bool` | delete that very object when `x` has a uid (`delete` with `uid`): `false` when it was gone already, `Refused(409, ...)` when another has its name |
  | `k.hold(c, manager, x, finalizer) -> T` | put the finalizer on `x` as read, and give the object as it is then; `Refused(409, ...)` when it has changed since |
  | `k.release(c, manager, x, finalizer) -> ()` | take the finalizer off; no error when the object is gone |
  | `k.event(c, x, manager, clock, reason, message, warning = false) -> ()` | say something about `x` as read, in an Event that `kubectl describe` shows under it (`"Created"`, `"made the Deployment"`), of type `Warning` when `warning` is `true`. The same thing said again about the same object raises the count and the time of the Event that is there. An Event of an object in no namespace is in `default`; a message is cut at 1024 bytes. It takes `create`, `get` and `patch` of events, and its error can be left: `let _ = k.event(...)` |

- `k.operate(watches, clock, rand, stop, report, sync, lease = None, workers = 4, max_ms = 5min, leading = None, webhooks = None) -> Result[(), IoError]` runs a whole operator: it follows the collections, queues the objects the changes are about, and calls `sync: fn(kube.Client, Str, Str) -> Result[kube.Outcome, dyn Error]` for each, with a copy of the client, the object's namespace (`""` for a kind in none) and its name. `watches` is a `List[kube.Watched]`: `kube.watch(c)` for the operator's own kind, and `kube.owned(c, "Site")` for a kind it makes, whose changes are about the `Site` that owns the object. `c` is a collection as above, also a labelled one.

  ```
  let watches = [kube.watch(site.sites()), kube.owned(k8s.deployments(), "Site")]
  let lease = root.env.get("POD_NAME").map(|pod| kube.lease(k.namespace(), "site-operator", pod))
  k.operate(watches, root.clock, root.rand, root.signals.stop_requested(), report, sync, lease: lease)?
  ```

  - `workers` objects are synced at once, one object by one worker at a time, a burst of changes as one, as `kube.work` does. An `Err` of `sync` goes to `report` (`"NAMESPACE/NAME: failed, will retry: ..."`) and is tried again after a backoff, 1 s doubling up to `max_ms`; a panic in `sync` is tried again too.
  - With a `lease` it waits to lead before it does anything, and says so to `report`. When `stop` closes, the calls of `sync` under way end first, then the lease is given up, so another replica leads at once, and the result is `Ok`. When the lease is lost, the result is the `Err` of `keep_leading`: nothing new is begun, and a call that takes longer than a fifth of the lease's duration (3 s of 15 s) is cancelled, before another replica can lead. A program ends then, for Kubernetes to start it again. Without a `lease` it works at once, alone.
  - `leading`, a `fn(Bool)`, is given `true` when the work begins, once this replica leads if there is a `lease`, and `false` when `operate` is done, for a gauge: `leading: Some(|now| gauge.set(if now { 1.0 } else { 0.0 }))`. It is not called when `stop` closes before that.
  - `kube.work`, `k.send_keys`, `k.wait_to_lead` and `k.keep_leading` are what it is made of, for an operator that needs another arrangement. `operate` of an `ExecClient` is the same: `sync` gets a `kube.Client`, lent by it (`lend`, above).
- **Objects in memory.** `.cached()` on a watch of `operate` keeps its objects in memory, and `kube.cached(c)` among the watches keeps those of `c` and starts no `sync` when they change:

  ```
  let watches = [
      kube.watch(site.sites()).cached(),
      kube.owned(k8s.deployments(), "Site").cached(),
      kube.cached(k8s.nodes()),
  ]
  ```

  - In `sync`, `k.read`, `k.all` and the look of `k.put` at the owner are then answered from memory, with no request, for the kinds that are kept, whatever namespace, labels or owner is asked for. Any other kind is asked of the API server, and so is a collection wider than the one kept: with `kube.cached(k8s.pods("shop"))`, a read of `k8s.pods("shop")` is from memory and one of `k8s.pods()` is not.
  - `sync` reads what it wrote: the answer to a write of its client is in memory before the call returns. What others change arrives with the watch, a moment later, and starts another `sync` when the collection is one whose changes do. A write that must not go by an old object is refused by the API server with a 409, as always (`k.hold`, `k.replace`, `k.remove`).
  - `k.live()` is the same client with every read asked of the API server: `let mut server = k.live()`, then `server.read(...)`.
  - No `sync` starts before the first list of every kept collection is there. An operator with a `lease` reads them when it leads.
  - Only `list` and `watch` are needed on a kind that is only read, not `get`.
  - An object is kept as its JSON text without `managedFields`, and decoded at each read. 10,000 pods of 3 KB take about 35 MB, and a read of one about 50 µs.
- **Indexes.** `kube.index(c, name, keys)` is a `kube.Index[T]`: `keys: fn(T) -> List[Str]` gives the values that an object is found by. `k.all_by(index, value) -> Result[List[T], kube.Error]` gives the objects that have `value` among them, by namespace and name:

  ```
  fn by_node() -> kube.Index[k8s.Pod] {
      kube.index(k8s.pods(), "node", |p| match p.spec.flat_map(|s| s.node_name) {
          Some(n) => [n],
          None => [],
      })
  }

  let watches = [kube.watch(site.sites()).cached(), kube.cached(k8s.pods()).indexed(by_node())]
  // in `sync`
  let there = k.all_by(by_node(), "node-1")?
  ```

  - `.indexed(index)` on a watch keeps its objects in memory, as `.cached()` does, and the index with them, by its `name`. A watch may have several of different names. An index of another kind than the watch, or a name twice, is a panic.
  - Without that, as from `k.live()` or outside `operate`, `all_by` reads the whole collection of the index and picks, so the answer is the same.
  - An object that does not decode as a `T` is in no index, and makes each `all_by` of it a `Mismatch` rather than be missing without a word.
- **Only the metadata.** `kube.metadata(c)` is the collection `c` as `kube.Meta`: `name`, `namespace` (`""` for a kind in none), `uid`, `labels`, `annotations`, `finalizers`, `created` (RFC 3339), `deleting` and `version` (its `resourceVersion`). The API server then sends no more than the metadata, for `k.read`, `k.all`, `k.send_keys` and the watches of `operate`, which with `.cached()` keep no more either:

  ```
  let watches = [kube.watch(site.sites()).cached(), kube.owned(kube.metadata(k8s.deployments()), "Site").cached()]
  ```

  - `k.put` with an `owner` needs no more than this in memory to know the object as the owner's.
  - A read of whole objects of a kind that is kept as metadata is asked of the API server.
  - `k.remove`, `k.hold`, `k.release`, `k.event` and `kube.owner` take a `Meta` too. `k.put`, `k.add` and `k.put_status` do not: they are a `Mismatch`, since the fields that are missing would be taken away.
  - `kube.check` and `kube.change` (below) take such a collection as well, for a rule or a label on any kind: `kube.change(kube.metadata(k8s.pods()), |ask| { let mut m = ask.object; m.labels["team"] = "web"; Ok(m) })`.
- **Webhooks.** The API server can ask a program about an object before it keeps it. `kube.check(c, f)` says whether an object of the collection `c` may be so, and `kube.change(c, f)` how it should be:

  ```
  fn hooks() -> List[kube.Hook] {
      [
          kube.check(site.sites(), |ask| {
              if ask.object.spec.replicas > 50 { Err("spec.replicas: at most 50") } else { Ok(()) }
          }),
          kube.change(site.sites(), |ask| Ok(with_defaults(ask.object))),
      ]
  }

  let webhooks = kube.webhooks(root.listen, "0.0.0.0:9443", "site-operator", hooks())
  k.operate(watches, root.clock, root.rand, stop, report, sync, lease: lease, webhooks: Some(webhooks))?
  ```

  - `f` of `check` is a `fn(kube.Ask[T]) -> Result[(), Str]`, and the text of its `Err` is what `kubectl` prints. That of `change` gives the object back, a `Result[T, Str]`. An `Ask` has the `operation` (`"CREATE"`, `"UPDATE"` or `"DELETE"`), the `object` as it would be (for a `DELETE`, as it is), the `old` one of an update (an `Option[T]`, `None` too when it does not decode as a `T`), the `user` and `groups` of who asks, and `dry_run`.
  - `change` sends the API server what `f` changed and nothing else, as a JSON Patch, so a field of the object that `T` does not have stays as it is.
  - An object that does not decode as a `T` is refused, with what is wrong. A panic in `f` is a 500, and then the `failurePolicy` of the webhook decides.
  - The API server asks at `/check/APIVERSION/PLURAL` and `/change/APIVERSION/PLURAL`, such as `/check/apps/v1/deployments`. What it asks about is in the program's manifest, in a `ValidatingWebhookConfiguration` for `check` and a `MutatingWebhookConfiguration` for `change`, both named as the Service is (or as `configuration:` says):

    ```yaml
    apiVersion: admissionregistration.k8s.io/v1
    kind: ValidatingWebhookConfiguration
    metadata: { name: site-operator }
    webhooks:
      - name: check.sites.example.com
        clientConfig: { service: { name: site-operator, namespace: site-operator, path: /check/example.com/v1/sites, port: 9443 } }
        rules:
          - { apiGroups: [example.com], apiVersions: [v1], resources: [sites], operations: [CREATE, UPDATE] }
        admissionReviewVersions: [v1]
        sideEffects: None
        failurePolicy: Fail
        timeoutSeconds: 5
    ```
  - Every replica answers, whether it leads or not. Told to stop, a program answers for 3 s more. `GET /ready` over HTTPS on the same address is a 200, for the pod's `readinessProbe`.
  - `kube.webhooks(listen, addr, service, hooks, configuration = "", certificate = None)`: `service` is the name of the Service in the program's own namespace. The program makes its certificate (ECDSA on P-256, for `SERVICE.NAMESPACE.svc`, valid for 90 days), keeps it in the Secret `SERVICE-certificate`, which the replicas share, and writes its authority as the `caBundle` of the webhooks that lead to the Service. After 60 days it makes the next one, has the API server trust both, and an hour later uses it, with no restart. That takes `create` of secrets, `get` and `update` of that one, and `get` and `patch` of the two configurations, and of the CustomResourceDefinition for `kube.convert`.
  - `certificate: Some(kube.certificate_files(fs, "/certs"))` uses the files `tls.crt` and `tls.key` of a directory instead, such as a mounted Secret of cert-manager's, and needs none of those permissions. A renewed file is used within a minute. cert-manager then writes the `caBundle`.
  - What goes wrong with the certificate or a configuration goes to `report`, and is tried again. Not being able to listen ends `operate` with that error.
  - `k.answer(webhooks, clock, rand, stop, report)` is for a program that has webhooks and nothing to sync.
  - For a rule about one object of a kind of one's own, a validation rule in its CustomResourceDefinition needs no webhook.
- **Versions of a kind.** `kube.convert(a, b, up, down)` among the webhooks converts between two versions of a kind of one's own, for a CustomResourceDefinition that serves both. `a` and `b` are its collections, `up: fn(A) -> Result[B, Str]` and `down: fn(B) -> Result[A, Str]`:

  ```
  kube.convert(v1.sites(), v2.sites(), |old| Ok(to_v2(old)), |new| Ok(to_v1(new)))
  ```

  - `limen gen crd.yaml --version v1` writes the types of one version, so each has a file, and `limen gen v1.lmn v2.lmn` the definition from both.
  - With three versions, two `kube.convert` are enough: `v1` becomes `v3` by way of `v2`.
  - The API server asks at `/convert/GROUP/PLURAL`, which the definition says; the program writes the `caBundle`:

    ```yaml
    spec:
      conversion:
        strategy: Webhook
        webhook:
          conversionReviewVersions: [v1]
          clientConfig: { service: { name: site-operator, namespace: site-operator, path: /convert/example.com/sites, port: 9443 } }
    ```
  - The metadata stays as it is, but for the labels and annotations of what the function gives. One that is there stays when the function gives `None` for all of them; an empty map takes them away.
  - The API server keeps an object in one version. What another cannot say is lost when somebody writes the object in that one, so a function keeps it in an annotation and takes it from there on the way back. The status is part of that: each version needs it, in its struct and in its schema, with `subresources: { status: {} }`.
  - An object that does not decode, or an `Err` of a function, fails the request, with the object's name in the message; that of a list fails the whole list. While no replica answers, a request that needs a conversion fails.
  - The API server may ask about a part of an object: when somebody applies on the server (`kubectl apply --server-side`, `k.apply`) in another version than they did before, it asks which fields of the new version theirs were. What a part lacks and the struct needs is filled in: empty text, 0, `false`, an empty list or map, the first name of an enum, the least number or length a range takes. So a function meets such values, and gives an `Err` only for what is wrong with a value that is there. The object itself is not changed by it: the API server takes only which fields there are.
  - Objects made in an old version are kept so until they are written again. Before a version is taken out of the definition, write each once.
- `kube.fake(net, listen, body, role = "", webhooks = [], exec = None)`, for tests, runs an API server in memory on the test's virtual network (section 12) while `body: fn(kube.Client, kube.Client) -> Result[(), dyn Error]` runs. The first client is the operator's, the second is for what others do, such as making the resource. An `Err` of `body` is a panic, so the test fails with its message.

  ```
  test "a Site gets its Deployment" (net: virtual Net, listen: virtual Listen) {
      kube.fake(net, listen, |k, user| {
          let mut user = user
          user.add(site.sites(), "test", example())?
          sync(k, "shop", "web")?
          let d = user.read(k8s.deployments("shop"), "web")? ?? panic("no Deployment")
          assert_eq(d.spec?.replicas, Some(2))
          Ok(())
      }, role: embed("deploy/base/rbac.yaml"))
  }
  ```

  - It holds objects of any kind and answers every call of a client: `get`, lists with `labelSelector` and with `metadata.name` or `metadata.namespace` in a `fieldSelector`, `create` (`generateName` too), server-side apply with the fields of each manager, merge patches, `PUT`, `/status` apart from the rest, conflicts by `uid` and `resourceVersion`, finalizers, and deleting what a deleted object owned. A watch sends each change until `body` ends. `operate`, leases and Events work on it. Its address is `kubernetes:80`, for a test's `Faults`.
  - `role` is a manifest, YAML with any number of documents, that has a `ClusterRole` or a `Role` in it. The first client may then do only what the rules allow, all of them as if bound to it, a `Role`'s in its own namespace, and an apply that makes an object needs `create` as well as `patch`, as in a cluster. Anything else is a 403 whose message is the rule that is missing: ``the role does not let it get services in the namespace shop: no rule has apiGroups: [""], resources: ["services"], verbs: ["get"]``. Only the calls that the test makes are checked. The second client may do everything, and so may both without a `role`.
  - `webhooks` is a list of `kube.check` and `kube.change`, asked about each object before it is kept, as a cluster asks them: a refusal is a 403 with the hook's text. When the manifest in `role` has webhook configurations, they say which operations each is asked about, and a hook that none of them names fails the test. With `kube.convert` among them, an object is given in the version of the collection it is asked for with, and kept in the one that the last `kube.convert` goes up to (`b`), so what a conversion loses is lost in the test too. No certificate is needed.
  - `exec: Some(f)` says what a command that the program runs in a pod gives: `f: fn(kube.Command) -> ProcessOutput` gets its `namespace`, `pod`, `container`, `words` and all of its `input`. The pod must be there, so a test adds it first, and with a `role` the first client needs `get` and `create` of `pods/exec`. Nothing listens on a pod's ports.
  - It is not a cluster: no schema is checked and nothing defaulted, a namespace need not exist, and no controller runs, so a Deployment gets no pods and a test writes the status it wants to see (`user.put_status`). An applied list replaces the one that is there, but for `ownerReferences` and `finalizers`; a cluster merges some lists by a key, such as containers by name.
- `k.send_keys(c, keys, clock, rand, report, owned_by = "")` follows `c` for good, as `keep_following` does, and sends the key of each object there is and of each that changes on the channel `keys`, for `kube.work`: `"namespace/name"`, or `"name"` for a kind in no namespace. With `owned_by: "Site"` it sends the keys of the `Site`s that own the object, from its owner references. An operator so watches its own kind and the kinds it makes, one task for each.
- `kube.Error` is `NoAnswer(IoError)` (no answer, or one that is not JSON), `Refused(Int, Str, Str)` (the HTTP status of 300 or more, with the reason and message of the server's answer: `Refused(409, "Conflict", "...")`), `NotOwned(Str)` and `Mismatch(Str)` (the object does not decode as `T`, or has no name or namespace where the call needs one). `e.message()` is a line for a person.
- Typed objects come from the `k8s` package (generated from Kubernetes v1.36.0's OpenAPI v3 description; a git dependency, `k8s = { git = "https://github.com/AlfonsoCampodonico/limen-k8s.git", tag = "v0.5.0" }`, that takes no capabilities). It has a struct for every type of core/v1, apps/v1, batch/v1, networking.k8s.io/v1, rbac.authorization.k8s.io/v1, apiextensions.k8s.io/v1, policy/v1, autoscaling/v2, certificates.k8s.io/v1, coordination.k8s.io/v1, node.k8s.io/v1, scheduling.k8s.io/v1, discovery.k8s.io/v1, admissionregistration.k8s.io/v1 and storage.k8s.io/v1 and those they use (`k8s.Deployment`, `k8s.CronJob`, `k8s.Ingress`, `k8s.ClusterRole`, `k8s.CustomResourceDefinition`, `k8s.ObjectMeta`), snake_case fields keyed by their JSON names (`resource_version: Option[Str] @key("resourceVersion")`; `group` and `continue` are `group_` and `continue_`; a JSON schema's `$ref` is `ref`, and `x-kubernetes-int-or-string` is `x_kubernetes_int_or_string`), `Option` for every field the API does not require, `Str` for times and quantities, `k8s.IntOrString` for `intOrString` (`k8s.port(80)` or `k8s.Int(80)`, `k8s.port_name("http")` or `k8s.Str("http")`; the number or the string in JSON and YAML, through its `@encode` and `@decode` functions, section 19), `json.Value` for free-form objects and a CustomResourceDefinition's schema-or-something-else fields (`additionalProperties`, `items`, `default`). Each type has a constructor taking its required fields in order and the others by name, `k8s.container("nginx", image: Some("nginx:1.27-alpine"))`; a kind's fills in `apiVersion` and `kind`, and a kind has `path()`, where its object is in the API (namespace "default" when its metadata has none). Where two groups have a type of one name, one has the plain name and the other its group in front: `k8s.DiscoveryEndpointPort` (core's is `EndpointPort`), `k8s.AdmissionServiceReference` and `k8s.AdmissionWebhookClientConfig` (apiextensions' are the plain ones) and `k8s.StorageTokenRequest` (authentication's is `TokenRequest`). For each kind that has a path in the API there is its collection, for the typed calls above (`k8s.deployments(namespace)`; core's `Endpoints` is `endpoints_`). With the calls that take a path they meet the client through `json`: `k.apply(d.path(), "me", json.to_value(d))`, and `let d: k8s.Deployment = json.from_value(got)?`.


### redis

Redis through its protocol (RESP2), written in Limen: no C library, and nothing to grant but the server's host.

```
use redis

let cache = redis.connect(root.net, "cache.internal:6379")?
cache.set("todo:1", json.encode(t), ttl: 1min)?
match cache.get("todo:1")? {
    Some(text) => ...,
    None => ...,
}
```

- `redis.connect(net, address, password = None, user = "")` connects to `address`: `host:port` or `redis://host:port` in plain TCP, `rediss://host:port` over TLS with the server's certificate checked (the port defaults to 6379). It logs in with `AUTH` when given a password, an `Option[secret.Secret[Str]]` such as `root.env.get("REDIS_PASSWORD").map(secret.hide)` (and a user, for an ACL user).
- Methods for the common commands: `get(key) -> Option[Str]`, `set(key, value, ttl = 0s)` (with `ttl`, an `Int[s]`, `SET ... EX`), `del(key) -> Bool`, `exists(key) -> Bool`, `incr(key, by = 1) -> Int`, `expire(key, seconds: Int[s]) -> Bool`, `ttl(key) -> Int[s]` (`-1s` for no expiry, `-2s` for no key), `publish(channel, message) -> Int` and `ping() -> Bool`. `run(words)` sends any other command, as its words, and returns the reply, a `redis.Reply` (which may gain variants, so a `match` on one needs a `_`): `Simple(Str)`, `Number(Int)`, `Bulk(Str)`, `Nil`, `Many(List[Reply])`. Each word goes as its own bulk string, so keys and values may hold any bytes. An error reply (`-ERR ...`) is `Err(Failed("redis: ..."))`.
- A `Client` is one connection, used by one task at a time. `redis.pool(net, address, size, password = None, user = "")` (`size` a `redis.PoolSize`, `Int where 1..`) and `redis.using(pool, |c| ...)` lend connections to tasks as `postgres.pool` does. After a command that was cut short, a `Client` takes no more commands, and a pool replaces it, as `postgres`'s does, and one the server closed while it waited.
- `redis.sessions(pool)`, `redis.answers(pool)` and `redis.cache(pool)` are stores for `session`, `idempotency` and `cache`.

### nats

NATS and JetStream through their own protocol, written in Limen: no C library, and nothing to grant but the servers' hosts, `rand` and `clock`. While it is new it is **experimental**: outside the promise of section 20.

```
use nats

let nc = nats.connect(root.net, root.rand, root.clock, "nats://nats.internal:4222")?
nc.publish("orders.new", json.encode(order))?

let orders = nc.subscribe("orders.*", queue: "billing")?
while let Some(m) = orders.next()? {
    bill(m.data)
}
```

- `nats.connect(net, rand, clock, address, login = None, name = "", echo = true, inbox = "_INBOX", patience = 1min, report = None)` connects to the first server of `address` that answers: `host:port` or `nats://host:port`, several with commas between them (the port defaults to 4222). `tls://host` insists on TLS, with the server's certificate checked; on `nats://` TLS is used when the server asks for it. `login` is a `nats.Login`: `Password(user, password)`, `Token(token)`, `Nkey(seed)` or `Creds(text)`, the text of a `.creds` file, each secret a `secret.Secret[Str]`. An address may hold one too, `nats://user:password@host` or `nats://token@host`. A login that is refused is `Err(Denied(...))`. With `echo: false` the client's own subscriptions don't get what it publishes; `inbox` is what the subjects for answers start with.
- A `Client` is one connection that any number of tasks use at once. It starts no task of its own: whichever task waits, for a message or an answer, reads the connection for all of them, and answers the server's pings. So a program that subscribes and then works for minutes without waiting for anything runs `nc.tend(stop)` in a task beside that, or the server takes it for dead.
- When the connection is lost, the task that reads connects again, to another server of the address or of the cluster, and subscribes again to what was subscribed. A call that needs the connection waits for that, for `patience` at most. `report` gets a line when the connection is lost, when there is one again, and when a handler of `serve` or `run` fails, for a log. What was published meanwhile is not sent again to who was away: NATS itself keeps nothing, JetStream does.
- `nc.publish(subject, data, headers = [], reply = "")` sends a message. `Ok` says it is on its way; `nc.flush(within = 10s)` waits until the server has handled all that came before, and is `Err(Denied(...))` when it did not let some of it be published. `nc.publish_all(messages)` sends an `Iter[Result[(Str, Str), IoError]]` of subjects and data in few writes. Data is a `Str`, which holds any bytes. A subject with a space, a line break or an empty word, a header that would start another, and data larger than the server takes are an `Err` before anything is sent.
- `nc.subscribe(subject, queue = "")` takes `*` for one word and `>` at the end for the rest; of the subscriptions with the same `queue`, one gets each message. `next()` waits for a `nats.Message` (`subject`, `data`, `reply`, `headers`, and `header(name)` in any case), and is None once the subscription ended; `next_within(time)` is `Err(TimedOut(...))` after that time. `stop()` ends it at once, `drain()` after what has arrived is taken. Waiting may be cancelled at any time without a message being lost. A subscription holds 524,288 messages or 64 MB for a program that is slow to take them; later ones are dropped, and `next` says so once with an `Err`.
- `nc.request(subject, data, within = 5s, headers = [])` waits for the first answer: `Err(Refused(...))` at once when nobody subscribes to the subject, `Err(TimedOut(...))` when no answer came. `nc.respond(m, data)` answers one. `nc.serve(subject, stop, handler, queue = "", tasks = 64)` answers requests until `stop` closes, with the `Ok` of `handler`; its `Err` or panic is what the other side's `request` fails with.
- `nc.close()` ends it: tasks that wait for messages get None.

**JetStream** stores what is published. `nc.jetstream(domain = "")` gives a `JetStream`, whose errors are `IoError`s; `nats.error_code(e)` is the number JetStream gave one, or 0.

```
let js = nc.jetstream()
js.stream("ORDERS", ["orders.>"], max_age: 24h)?
js.publish("orders.new", json.encode(order), id: order.id)?

let billing = js.consumer("ORDERS", "billing", ack_wait: 30s)?
billing.run(root.signals.stop_requested(), |m| Ok(bill(db, json.decode(m.data)?)?))?
```

- `js.stream(name, subjects, retention = "", storage = "", max_age = 0ms, max_bytes = 0, max_messages = 0, duplicates = 0ms, replicas = 0, more = [])` makes a stream or changes the one there is. What is left out is JetStream's default for a new one and stays as it is in an old one; `more` has any other field of JetStream's configuration, by its own name, as `json.Field`s. `js.stream_info`, `js.delete_stream`, `js.purge(stream, subject = "")`, `js.message(stream, seq)` and `js.last_message(stream, subject)` do what they say.
- `js.publish(subject, data, id = "", expect = None, headers = [], within = 5s)` waits until the message is stored, and gives a `nats.Ack` (`stream`, `seq`, `duplicate`). One with an `id` is stored once, however often it is published within the stream's `duplicates`, and is then sent again by itself when the connection is lost. With `expect`, it is stored only when that is the number of the last message on its subject. `js.publish_all(messages)` sends many without waiting for each, and is `Ok` when all are stored.
- `js.consumer(stream, name, filter = [], start = None, ack_wait = 30s, max_tries = 0, max_unacknowledged = 0, more = [])` makes or changes a durable consumer. `start` is a `nats.Start`: `First`, `New`, `Last`, `LastOfEach`, `Seq(n)` or `At(ms)`. `run(stop, handler, tasks = 16, ahead = 0)` handles its messages, each a `nats.Delivery` (`subject`, `data`, `headers`, `stream`, `consumer`, `seq`, `tries`, `pending`, `at`), until `stop` closes: a handler's `Ok` acknowledges the message, its `Err` or panic has it given out again, after a second and then twice as long each time, up to a minute. A handler may take longer than `ack_wait`: JetStream is told that it is at it. Each message is handled at least once, and after a lost connection perhaps again. By hand: `fetch(n, within = 5s)` and `next(within = 5s)`, then `ack`, `confirm` (which waits until JetStream has it), `nak(m, delay = 0ms)`, `term` or `working`. `progress()` says how far it is, and `js.delete_consumer(stream, name)` deletes it.
- `js.bucket(name, history = 0, ttl = 0ms, max_bytes = 0, storage = "", replicas = 0, more = [])` makes or changes a bucket of keys and values. `get(key)` is an `Option[nats.Entry]` (`key`, `value`, `revision`, `at`, `deleted`); `put`, `create` (the key must have no value) and `update(key, value, revision)` (the revision must be its last) give the new revision, and the last two `Err(AlreadyExists(...))` when that is not so; `delete`, `purge`, `keys(filter = ">")`, `history(key)`, and `js.delete_bucket(name)`. `watch(filter = ">")` gives the value of every key and then each change: `next()`, `next_within(time)`, `caught_up()`, whether the values of the start are through, and `stop()`.

It is written for servers from 2.10 on. Not here: consumers that push or that are ordered (a durable one or `watch` does), object stores, and NATS over WebSocket.

### kafka

Kafka through its own protocol, written in Limen: no C library, and nothing to grant but the brokers' hosts. For Kafka 2.4 and later and for what speaks its protocol; tested against Kafka 4.1 and 3.9 and Redpanda, and in one group with Java's client and Go's franz-go. It is new, and outside the promise of section 20 for now.

```
use kafka

let k = kafka.connect(root.net, root.rand, root.clock, "kafka.shop.svc:9092")?
k.send("orders", kafka.message(json.encode(order), key: Some(order.customer)))?

let c = k.consumer("billing", ["orders"], report: Some(|e: kafka.Event| root.stderr.print(e.line())))
c.run(root.signals.stop_requested(), |r| {
    let order: Order = json.decode(r.value)?
    bill(order)
})?
```

- `kafka.connect(net, rand, clock, brokers, tls = false, login = None, weak_login = false, packing = None, timeout = 30s, max_batch = 900000, name = "limen", rack = "")` asks the cluster who its brokers are through one of `brokers`, `host:port` or several with commas between (the port defaults to 9092), and checks that they have the requests it makes. The program needs a `net` grant for every broker, by the names the brokers give themselves (`advertised.listeners`). `tls` connects with TLS, certificates checked; `net.trusting(ca)` and `net.presenting(cert, key)` bring a CA or a certificate of your own. Any number of tasks may use a `Client` at once. `k.close()` closes its connections.
- Logins (SASL): `kafka.plain(user, password)`, `kafka.scram_sha256(user, password)`, `kafka.scram_sha512(user, password)`, with a `secret.Secret[Str]`, and `kafka.token(|| ...)` (OAUTHBEARER), whose function gives the token for each new connection. `plain` and `token` send what others could read, so without `tls` they are an `Err` unless `weak_login` is `true`. A login that the brokers let last only so long is made anew before it ends. There is nothing that makes the tokens of a cloud's IAM (Amazon MSK's, say): the function has to.
- `k.send(topic, m) -> Result[Sent, IoError]` returns the message's `partition` and `offset` once every in-sync replica has it (`acks=all`). `k.send_all(topic, messages)` sends many at once and returns where each was put. What tasks send to one partition at the same time shares a batch, so many tasks sending one message each are quick too. A batch whose answer was lost goes again under its number (Kafka's idempotent producer), so it is there once and in order. An `Err` after `timeout`, or a cancelled task, leaves open whether the message is there. `packing` is how batches are packed: `Some(kafka.Zstd)` or `Some(kafka.Gzip)`. `max_batch` must not be more than the topics' `max.message.bytes`.
- `kafka.message(value, key = None, headers = [])` makes a message; values and keys may hold any bytes. Messages with one key go to one partition, the same one as with Java's client; those without go to the partitions in turn. `{ m with partition: Some(3) }` and `{ m with time: Some(t) }` set what else there is. `kafka.tombstone(key)` has a compacted topic forget the key.
- `k.consumer(name, topics, start = None, sharing = None, session = 45s, grace = 20s, report = None)` is a consumer of the group `name`, and `c.run(stop, |r| ...)` gives the handler one `Record` after the other until `stop` closes. Each partition has a task of its own, so messages of one partition are handled in order and those of several at once. `c.run_batches(stop, |rs| ...)` gives all that has come of a partition, up to about a megabyte, in one call.
  - A message is done when the handler returns `Ok`. What is done is kept in Kafka every second, when a partition goes to another consumer, and at the end. So every message is handled at least once: after a crash the last second's messages come again.
  - After an `Err` the handler gets the same message again, after half a second at first and 30 at most, and the partition waits for it. To set aside a message that can never be handled, send it to another topic or log it, and return `Ok`. A panic ends `run` and is passed on.
  - When `stop` closes, or a partition is taken away, the handler at work has `grace` to end, and is then cancelled. A consumer that is not heard of for `session` loses its partitions.
  - `start` is where a partition begins that the group has not read from: `Some(kafka.Latest)`, or from its first message. A partition added to the topic while the consumer runs is read from its first message in either case.
  - `sharing` is how the group shares out partitions: `Sticky`, unless given, moves only those that have to move, and is the `cooperative-sticky` of other clients, which Java's has on by default; `Some(kafka.Range)` is for a group whose other consumers know only `range`.
  - `run` goes on trying while brokers are away, and returns an `Err` only for what trying does not help: a topic that does not exist, a login that is refused. `report` hears of everything else, as an `Event` (`Gained`, `Gave`, `Failing`, `Skipped`, `Trouble`, and more may come): `e.line()` is its line for a log, and `e.is_failure()` whether a person should look at it.
- A `Record` has `topic`, `partition`, `offset`, `time`, `key`, `value`, `deleted` (a tombstone, whose `value` is `""`) and `headers`; `r.header(name)` finds one. Every way of packing that Kafka has can be read (gzip, Snappy, LZ4, Zstandard), each batch's checksum is checked, and messages of transactions that were given up are left out. With `rack`, a consumer reads from a replica in its own zone where the brokers allow it (`replica.selector.class`).
- Without a group: `k.read(topic, partition, offset, wait = 500ms)` returns messages from `offset` on, `[]` when none came within `wait`; `k.spans(topic)` is each partition's `first` and `next` offset, and `k.offsets_at(topic, time)` the first offset of that time or later.
- `k.topics()`, `k.create_topic(name, partitions = 0, replicas = 0, settings = [])` (0 is the brokers' default; a topic that exists is `Err(AlreadyExists(...))`), `k.delete_topic(name)`, and `k.lag(name, topic)`, how many messages a group has before it in each partition. `kafka.error_code(e)` is the number of Kafka's error in an `IoError`, if it has one.
- Not supported: sending in transactions, the newer group protocol of KIP-848 (`group.protocol=consumer`), and static membership (`group.instance.id`).

### stream

Files larger than memory, a piece at a time, in constant memory. `lines` and `chunks` return an `Iter` (section 6) that a `for` loop or `take`, `filter` and `map` read; the others fold: it hands every piece to `f` with what `f` returned for the piece before, from `init`, and returns what `f` returned last (or the reading error). The file is read with `fs.read_at`, so nothing stays open between pieces.

```
let errors = stream.fold_lines(root.fs, "app.log", 0, |n, line| if line.contains("ERROR") { n + 1 } else { n })?
let total = stream.fold_gzip_lines(root.fs, "big.log.gz", 0, |sum, line| sum + line.len())?
```

| Item | Meaning |
| --- | --- |
| `fold_chunks(fs, path, init, f, size = 65536)` | every chunk of `size` bytes (the last may be shorter): `f: fn(T, Bytes) -> T`. `size` is a `stream.ChunkSize`, `Int where 1..` |
| `fold_lines(fs, path, init, f)` | every line: `f: fn(T, Str) -> T`. Lines end at `\n`, a `\r` before it is dropped, and a last line without a newline counts too |
| `fold_gzip_chunks(fs, path, init, f)`, `fold_gzip_lines(fs, path, init, f)` | the same over what a gzip file holds, decompressed as it is read (`compress.fold_gunzip`), every member's checksum checked. A 132 MB log, 18 MB gzipped, goes through in 2.1 s with 9.6 MB of memory, natively |
| `each_line(fs, path, f)` | runs `f: fn(Str)` on every line, for its effect |
| `lines(fs, path)` | `Iter[Result[Str, IoError]]`: each line as `Ok`, split as `fold_lines` does; a reading error is the last value. Only the lines read are read from the file: `stream.lines(fs, p).take(10)` reads the start |
| `chunks(fs, path, size = 65536)` | `Iter[Result[Bytes, IoError]]`: each chunk of `size` bytes as `Ok`, as `fold_chunks` reads them |

### http2

An HTTP/2 client and server (RFC 9113), written in Limen over a `Conn`, gRPC's transport among other things.

```
use http
use http2

let c = http2.connect(root.net, "api.example.com:443")?
let r = c.request("POST", "/v1/items", [http.Header { name: "content-type", value: "application/json" }], body)?
root.stdout.print("{r.status} {r.body.to_str()}")
c.close()
```

- `http2.connect(net, "host:port") -> Result[Client, IoError]` connects over TLS offering `h2` (`Net.offering`), with the certificate checked as for `connect_tls` through `net`'s trust. A server that does not agree to `h2` is `Err(Failed("http2: the server at host:port did not agree to HTTP/2 (ALPN: ...)"))`. `http2.connect_plain(net, "host:port")` speaks HTTP/2 over plain TCP with prior knowledge (h2c), for servers inside a cluster or tests; upgrading an HTTP/1.1 connection is not supported. Both send the connection preface and SETTINGS (server push turned off) before returning.
- `c.request(method, path, headers, body) -> Result[Response, IoError]` sends one request on a stream of its own. `headers` is a `List[http.Header]`, sent with lower-case names; `body` is `Bytes` (`bytes([])` for none). Connection-specific headers (`Connection`, `Keep-Alive`, `Proxy-Connection`, `Transfer-Encoding`, `Upgrade`) and a `TE` other than `trailers` are refused with an `Err` before anything is sent. `c.get(path, headers = [])` is a GET with no body. `c.request_within(clock, ms, method, path, headers, body)` gives up after `ms` with `Err(TimedOut("http2: timed out after MS ms"))`, resetting the stream (CANCEL); the connection stays usable.
- `http2.Response` has `status`, `headers` (`List[http.Header]`, lower-case names, the pseudo-headers left out), `body` (`Bytes`) and `trailers`, the header fields sent after the body (gRPC's `grpc-status`). `r.header(name)` and `r.trailer(name)` find one by name in any case. Informational (1xx) heads are passed over. An error status is a response like any other; `Err` is for a request that got no response.
- Many tasks may use one client at once, each request a stream of its own on the one connection, its frames interleaved with the others'. A group's tasks cannot outlive it, so the client starts no task to read the connection: whichever task is waiting for a response reads for all of them and hands the reading on to another waiting task. A request whose task is cancelled resets its stream.
- Flow control works both ways: a body is sent as the server's connection and stream windows allow (a body larger than the initial 65535-byte window waits for the server's `WINDOW_UPDATE`s), and what arrives is given back at once. SETTINGS are acknowledged and followed (`INITIAL_WINDOW_SIZE`, `MAX_FRAME_SIZE`), PINGs answered, padding removed, and header blocks in HEADERS and CONTINUATION frames decoded with HPACK (the `hpack` module below) against the server's dynamic table. Requests are encoded without adding to the table.
- A server that resets a stream (RST_STREAM) fails that request: `Err(Failed("http2: the server reset the stream (CODE)"))`. A GOAWAY fails the requests above its last stream (`"http2: the server is going away (CODE: detail) and did not process the request"`, safe to send again on a new connection), lets those below it finish, and refuses new ones. A frame the protocol does not allow (too large, the wrong length, on the wrong stream, an HPACK block that does not decode, a header block interrupted, PUSH_PROMISE) is a connection error: the client sends GOAWAY, closes the connection, and every request on it is `Err(Failed("http2: ..."))` saying what was wrong. It never panics on what the server sends.
- `c.open(method, path, headers) -> Result[Exchange, IoError]` starts a request whose body is sent, and whose response is read, as they go, on a stream of its own; the headers are checked as for `request`. `x.send(data)` sends a piece of the body as the windows allow, `x.close_send()` ends it, `x.head()` waits for the response's status and headers, `x.read()` is the next piece of the response's body as it came (`None` at its end), and `x.trailers()` the fields after it once `read` gave `None`. `x.end()` forgets the stream, resetting it (CANCEL) if the server is still sending; call it once done, however the exchange went. `c.open_within(clock, ms, method, path, headers)` ends every wait of the exchange `ms` from when it opened, with `Err(TimedOut("http2: timed out after MS ms"))`. What arrives is held until it is read, at most 64 MB at a time on a stream.
- `c.usable(clock) -> Bool` is whether new requests can be made on the connection: it reads what the server has sent by now, without waiting, so it knows of a GOAWAY or a closed connection that came while no request was under way. `http2.unprocessed(e) -> Bool` is whether the error of a request says that the server did nothing with it (REFUSED_STREAM, or a GOAWAY that leaves it out), so that it is safe to make again elsewhere. `x.ready()` is whether an exchange's `read` has something without waiting.
- `c.close()` sends GOAWAY and closes the connection.
- Not supported: server push (turned off), priorities (ignored), and h2c upgrade. Nor does a request wait when as many run as the server takes at once (`SETTINGS_MAX_CONCURRENT_STREAMS`): it is an error that `http2.unprocessed` knows.
- `http2.upstream(net, clock, url, name = "") -> Result[http.Upstream, IoError]` is the server of `url` for requests whose bodies, and whose answers', go through in pieces, as `http.upstream` is over HTTP/1.1. An `http://` server must be known to speak HTTP/2. Requests share a connection, and another one is opened when the server takes no more on those there are. An answer is taken from the server as it is read, at most 256 KB ahead. A request without a body goes out again, once, when its connection ends before the answer begins, unless it is a POST or a PATCH, or when the server says that it did nothing with it. `name` is as for `http.upstream`.

The server answers each request in a task of its own:

```
use http2

let l = (root.listen.offering(["h2"])?).on_tls("127.0.0.1:8443", cert, key)?
let e = http2.server(root.clock).serve_forever(l, |r| http2.text(200, "hello {r.path}"))
```

- `http2.server(clock) -> Server` holds a connection's limits: `idle_ms` (60 s) with no request on it, `wait_ms` (30 s) for one wait on the client (more of a body, room to send, a write), `max_streams` (128) requests at once, and `max_body` (64 MB) for a body read whole, `window` (65,535 bytes) for how much of each body may come before it is read, and `log_panics` (`true`) for the line a handler that panics writes to stderr. Change them with `with`; `0` turns a time limit off. `s.serve_conn(c, handler)`, `s.serve_calls(c, handler)` and `s.serve_forever(l, handler)` serve within them; the functions of the same names have no time limits, so use a `Server` for anything that listens on a network.
- Stopping cleanly: `s.serve_until(listener, stop, handler) -> Result[(), IoError]` and `s.serve_calls_until(listener, stop, handler)` are `serve_forever` and `serve_calls` until `stop: Chan[()]` closes or gives a value (`root.signals.stop_requested()`, say), through `http.accept_until`: the listener is closed, so new connections are refused, and each connection tells its client to start no more requests: GOAWAY with NO_ERROR and a PING. Requests that were on their way are still taken. Once the client has answered the PING, the connection sends a GOAWAY naming the last stream it took, refuses streams that start after it (REFUSED_STREAM, which a client may send again on another connection), lets the requests under way finish, and closes once the last has ended. What is still running `stop_ms` (a `Server` field, 25 s) after the stop is cancelled; `0` waits for ever. Each returns once every connection has ended: `Ok(())`, or the error that stopped accepting. A `serve_calls_until` handler whose stream has no end of its own (a subscription) captures `stop` too and finishes there, or is cut off after `stop_ms`. The `http2` client reports a request refused this way as `Err(Failed("http2: the server is going away (NO_ERROR): no new requests"))`.
- HTTP/1.1 and HTTP/2 on one port, with one handler: `s.serve_both_until(listener, stop, one, handler)` serves each connection in the version its client speaks. That is HTTP/2 when the two agreed on it (`root.listen.offering(["h2", "http/1.1"])`), or when its first bytes are HTTP/2's, and HTTP/1.1 otherwise. `handler` takes an `http.Call`, as `http.serve_calls` has it. `s` has the limits of an HTTP/2 connection, and `one`, an `http.Server`, those of an HTTP/1.1 one and the `max_body` of `c.whole()` for both. `s.serve_both(c, one, handler)` is for one connection.
- `http2.serve_conn(c, handler: fn(Request) -> Response) -> Int` serves one connection until the client closes it, reading each request whole, and returns how many requests it answered. The connection is one that agreed to `h2` (`Listen.offering`) or a plain one whose client speaks HTTP/2 from its first byte. `http2.serve_forever(l, handler)` does it for each connection a listener accepts and returns the error that stopped it. A handler that panics, or whose response HTTP/2 has no place for (a `Connection` header, a line break in a value), is a 500; a body over `max_body` is a 413. A handler that panics, here or in `serve_calls`, writes `http.panic_line` to stderr, as in `http`, unless the `Server`'s `log_panics` (`true` by default) is `false`.
- `http2.Request` has `method`, `path`, `scheme`, `authority`, `headers` (lower-case names, the pseudo-headers left out, `cookie` fields joined), `body` and `trailers`; `r.header(name)` finds one. `http2.respond(status, headers, body, trailers = [])` and `http2.text(status, body)` make a `Response`, with `content-length` added when it is not given, and `http2.new_request(method, path, headers, body)` a `Request` to call a handler with, in a test say; both types may gain fields. No body is sent for HEAD, 204 or 304.
- `http2.serve_calls(c, handler: fn(Call) -> Result[(), IoError])` is for handlers that read and write as they go. `call.request` is the head; `call.read()` is the next piece of the body, `None` at its end, and gives the client room to send more; `call.body()` is the rest of it whole, and `call.trailers()` what came after it; `call.ready()` says whether `read` would give something without a wait. `call.send_head(status, headers = [])`, then `call.send(data)` as often as wanted, waiting for the client's windows, then `call.finish(trailers = [])`. One task may read while another sends. A handler that returns an `Err`, panics or does not finish resets the stream (INTERNAL_ERROR). `call.wait_gone()` waits until the client has given the call up, or its connection ended: for an answer that goes on for as long as the client wants it, in a task beside the one that sends.
- `http2.serve_raw(l, handler: fn(Raw, mut Reply))`, for servers that must be as fast as they can be, answers a connection's requests in the task that reads it, one after another in the order they came, where the functions above start a task for each: a handler that waits holds up the requests behind it on its connection. The answers to all that one read brought go out in one write. `r.method()`, `r.path()`, `r.authority()`, `r.headers()` and `r.header(name) -> Option[Str]` are the request, and `r.body` its body, a `Str`, whole. The handler answers once, with `out.send(status, content_type, body, trailers = [])` or `out.send_with(status, headers, body, trailers = [])`; the server adds content-length when there are no trailers. A handler that sends nothing, or something HTTP/2 has no place for, or that panics (as it does when it sends twice), is a 500. `http2.serve_raw_conn(c, handler) -> Int` serves one connection, and `s.serve_raw`, `s.serve_raw_conn` and `s.serve_raw_until(l, stop, handler)` serve within the limits of the `Server` `s`. Requests are read as strictly as by `serve_conn`. The same handler does for `http3.serve_raw`.
- `http2.raw(r: Request) -> Raw` makes a request for a raw handler by hand, and `http2.ask(raw, handler) -> Reply` is what the handler answers to it, with no connection, as a test may want: `reply.answer() -> Response` is that answer as a client would have it, without the content-length the server adds, and `reply.parts()` its `(status, content type, headers, body, trailers)`.
- A malformed request (pseudo-headers missing, repeated or out of place, upper-case or connection-specific names, a body that is not as long as its `content-length`) resets its stream; a request past `max_streams` is refused (REFUSED_STREAM, safe to send again). A frame the protocol does not allow ends the connection with GOAWAY, as do a header block over 64 KB and a client that resets 1000 more requests than it lets be answered. A connection with no request on it for `idle_ms` gets GOAWAY and is closed, whatever PINGs it sends. The server never panics on what a client sends.
- Not supported: server push, priorities (ignored) and h2c upgrade.

### hpack

HPACK, HTTP/2's header compression (RFC 7541), in Limen, as the `http2` module uses it. Pure.

- `hpack.table(max = 4096) -> Table` is a dynamic table of at most `max` bytes. Each side of a connection keeps one table per direction; a `Table` is a value, so `encode` and `decode` return the table after the block alongside their result.
- `hpack.decode(t, block, max_list = 262144) -> Result[(List[(Str, Str)], Table), Str]` decodes one header block: indexed fields, literals with and without indexing and never indexed, Huffman-coded strings, and table size updates (only at the start of a block, and never above the table's limit). A block that does not decode is an `Err` saying why (`"hpack: index 70 is not in the table"`, `"hpack: a string is cut short"`, `"hpack: bad padding at the end of a Huffman string"`, ...), as is a header list larger than `max_list` bytes counted as RFC 9113 counts them.
- `hpack.field(mut t, b, from, to, first) -> Result[(Field, Int), Str]` reads one field of a block that is `b` up to `to`, for a caller that wants no list of them, and says where the next one starts; `first` is true at the start of the block. `f.name` and `f.value` are the field, and `f.kind` says what it is to a message of HTTP/2: `Method`, `Path`, `Scheme`, `Authority`, `Cookie`, `Length` (a content-length), `Plain`, or `Wrong` when no message may have it (a name that is not a token in lower case, one that speaks of the connection, a value with a line break or a NUL). `Nothing` is no field: the block ended after changes of the table's size.
- `hpack.encode(t, fields, huffman = true, index = true) -> (Bytes, Table)` encodes a block: a field the static table holds whole as its index, others as literals with a name index where one exists. With `index` they are added to the table; with `huffman` each string is Huffman-coded when that is no longer. It matches RFC 7541 Appendix C byte for byte.
- `hpack.resize(t, max)` changes the table's size; the next `encode` starts with the size updates the peer needs.
- `hpack.huffman(s) -> Bytes` and `hpack.unhuffman(raw) -> Result[Str, Str]` are the Huffman code of one string, which QPACK shares; `hpack.unhuffman_at(raw, from, to)` reads it from part of `raw`. `hpack.new_field(name, value) -> Field` is a field with its kind, and `hpack.with_value(f, value)` one with another value.

### http3

An HTTP/3 client and server (RFC 9114), written in Limen over QUIC (RFC 9000, 9001 and 9002), so over UDP and always encrypted. Requests and responses are `http2`'s types, so one handler can answer both protocols. The TLS handshake inside QUIC is OpenSSL's, of any version Limen builds with.

```
use http2
use http3

// client: --grant net=api.example.com:443/udp
let c = http3.connect(root.net, root.clock, root.rand, "api.example.com:443")?
let r = c.get("/v1/items")?
root.stdout.print("{r.status} {r.body.to_str()}")
c.close()

// server: --grant listen=0.0.0.0:443/udp
let l = http3.listen(root.listen, root.clock, root.rand, "0.0.0.0:443", cert, key)?
let e = http3.server().serve_forever(l, |r| http2.text(200, "hello {r.path}"))
```

- `http3.connect(net, clock, rand, "host:port") -> Result[Client, IoError]` connects, with the certificate checked as for `connect_tls`, through `net`'s trust and with the certificate `net` presents. It gives up after 10 seconds.
- `c.get(path, headers = [])`, `c.request(method, path, headers, body)` and `c.request_within(ms, ...)` are as in `http2`, and give an `http2.Response`; so are `c.open(method, path, headers)` and `c.open_within(ms, ...)`, whose `Exchange` has `send`, `close_send`, `head`, `read`, `trailers` and `end`. Any number of tasks may use one client at once, each request on a stream of its own, and a lost packet holds back only the streams it carried. `c.close()` ends the connection, and every request on it with an `Err`.
- A connection on which nothing happens for 30 seconds ends, and the next request on it is an `Err`. While a request is under way the client keeps it open.
- `http3.listen(listen, clock, rand, "host:port", cert, key) -> Result[Endpoint, IoError]` listens on a UDP port, with the certificate and key as `Listen.on_tls` takes them. `l.port()` is the port, and `l.close()` closes it, and with it every connection.
- `http3.server() -> Server` holds the limits: `wait_ms` (30 s) for one wait on the client, `max_conns` (10,000) connections at once, `max_streams` (128) requests at once on each, `max_body` (64 MB) for a body read whole, `log_panics` and `stop_ms` (25 s) as in `http2`. Change them with `with`. `s.serve_forever(l, handler)` calls a `fn(http2.Request) -> http2.Response` for each request, in a task of its own, and returns the error that stopped it; `s.serve_calls_forever(l, handler)` takes a `fn(Call) -> Result[(), IoError]`, whose `Call` is used as `http2`'s is. `s.serve_until(l, stop, handler)` and `s.serve_calls_until(l, stop, handler)` stop cleanly: no new connection is taken, each client gets GOAWAY, requests under way finish, and what is left after `stop_ms` is cut off.
- `s.serve_raw(l, handler: fn(http2.Raw, mut http2.Reply))` and `s.serve_raw_until(l, stop, handler)` serve with a handler as `http2.serve_raw` takes, about ten times cheaper for small answers: the task that has the connection answers its requests one after another, and the answers to all that came together leave together. A handler that waits holds up every request behind it on its connection. Here `wait_ms` is how long a connection may have requests or answers under way with none of them moving before it is closed.
- A browser asks over TCP first, and moves to HTTP/3 when a response says it can: `http3.alt_svc(port, max_age = 1d)` is the `alt-svc` header to add to the responses of the HTTP/1.1 or HTTP/2 server on the same port number.
- What a client sends that HTTP/3 or QUIC does not allow ends the request or the connection, with the code the protocol gives it, and never panics. Until a client has shown that it receives at its address, the server sends it no more than three times what it sent.
- A connection goes on when the client's address changes. The server follows a client whose NAT gave it another port, or that moved to another network, once it has shown that it receives there. A client of this module moves when it gets no answers and the system would now reach the server from another address of the machine's, as after a change of Wi-Fi.
- What is sent keeps to what the network takes: the rate at which data arrives and the shortest round trip are measured, as BBR version 3 does, and data is sent at that rate. A path that loses packets by itself, as radio links do, keeps most of its speed up to about one lost in ten, and one that loses them because it is full is given less. Datagrams grow from 1,200 bytes to what the path carries, up to 8,952.
- Not supported: server push, priorities (ignored), CONNECT, 0-RTT and HTTP datagrams.

### qpack

QPACK, HTTP/3's header compression (RFC 9204), as the `http3` module uses it: with the static table alone, so header blocks do not depend on each other and none waits for another. Pure.

- `qpack.encode(fields, huffman = true) -> Bytes` encodes a header block: a field the static table holds whole as its index, others as literals, with a name index where one exists.
- `qpack.decode(block, max_list = 262144) -> Result[List[(Str, Str)], Str]` decodes one. A block that does not decode, or that refers to a dynamic table, is an `Err` saying why, as is a header list larger than `max_list` bytes.
- `qpack.start(b, at, to) -> Result[Int, Str]` and `qpack.field(b, at, to) -> Result[(hpack.Field, Int), Str]` read a block that is `b` from `at` to `to` a field at a time, without a list: where the first field is, then each field and where the next one starts.

### quic

QUIC connections and their streams, as `http3` uses them. **Experimental**: it is outside the promise of section 20 and may change in any release. Its functions are described in the module itself (`src/std/quic.lmn`).

### grpc

A gRPC client and server, over `http2`, with messages in protobuf's wire format (`protobuf` above).

```
use grpc

pub struct HelloRequest {
    pub name: Str @field(1),
}

pub struct HelloReply {
    pub message: Str @field(1),
}

let c = grpc.connect(root.net, "greeter.example.com:443")?
let r: HelloReply = c.call("/helloworld.Greeter/SayHello", HelloRequest { name: "Ada" })?
root.stdout.print(r.message)
c.close()
```

- `grpc.connect(net, "host:port") -> Result[Client, IoError]` connects over TLS as `http2.connect` does (the certificate checked through `net`'s trust, `h2` agreed by ALPN), and `grpc.connect_plain(net, "host:port")` over plain TCP as `http2.connect_plain` does (h2c with prior knowledge, for servers inside a cluster). `c.close()` ends the connection; calls still waiting end `UNAVAILABLE`. Many tasks may make calls on one client at once, each a stream of its own.
- `c.call(path, req, metadata = []) -> Result[Resp, Status]` calls the method at `path` (`"/package.Service/Method"`) with the message `req` and waits for the one message that answers it. It is a POST with `content-type: application/grpc` and `te: trailers`, then `metadata` (a `List[http.Header]`, sent as headers; the value of a name ending in `-bin` is sent as given, base64 already), and the body framed as gRPC frames a message: a byte 0 (not compressed), the length in four bytes, big-endian, and `protobuf.encode(req)`. `Req` and `Resp` are structs with `@field` numbers, as for `protobuf.encode` and `protobuf.decode`: the compiler writes `call` for each pair of types it is used with, so both must be known where it is used, `Resp` usually from the result's type (`let r: HelloReply = c.call(path, req)?`), or the call is E0212 ("`grpc.call` needs to know the type it converts here, and it is the type parameter `T`"), as is a type with no protobuf form ("`grpc.call` cannot convert `Bare`: field `id` of `Bare` has no `@field` number"). Metadata may not take gRPC's names or HTTP/2's (a name starting with `:` or `grpc-`, `content-type`, `te`, and the connection-specific ones): such a call is `INTERNAL` before anything is sent.
- `c.call_within(clock, ms, path, req, metadata = [])` is `call` with a deadline: the server is told it (`grpc-timeout`, in milliseconds, or a coarser unit past eight digits), and a call still waiting after `ms` on `clock` is `DEADLINE_EXCEEDED`, its stream reset; the connection stays usable. A deadline of 0 or less is `DEADLINE_EXCEEDED` before anything is sent.
- `c.call_bytes(path, req, metadata = []) -> Result[Bytes, Status]` and `c.call_bytes_within(clock, ms, path, req, metadata = [])` are the same with the messages as `Bytes`, encoded and decoded by the caller.
- `grpc.Status` has `code` (a `grpc.Code`), `message` (`Str`) and `details` (`Bytes`); it may gain fields, so make one with `grpc.fail` and add details with `with`. `grpc.Code` has gRPC's seventeen codes, numbered 0 to 16 in this order: `Ok`, `Cancelled`, `Unknown`, `InvalidArgument`, `DeadlineExceeded`, `NotFound`, `AlreadyExists`, `PermissionDenied`, `ResourceExhausted`, `FailedPrecondition`, `Aborted`, `OutOfRange`, `Unimplemented`, `Internal`, `Unavailable`, `DataLoss`, `Unauthenticated` (written `grpc.NotFound` outside the module). `code.number()` is its number, `code.name()` its name as gRPC writes it (`NOT_FOUND`), and `grpc.code_of(n)` the code numbered `n`, `Unknown` for a number gRPC does not have. `status.message()` is `grpc: NOT_FOUND: no such item` (`grpc: NOT_FOUND` with no message), so a `Status` is an `Error` (section 4).
- How a call ends: the status comes from the trailers, or from the headers when the response has no body (trailers-only). `grpc-status` `0` is a success, with the response's message; any other is `Err(Status)` with that code (a number gRPC does not have reads as `Unknown`), the message from `grpc-message`, percent-decoded, and the details from `grpc-status-details-bin`, base64-decoded (no bytes when it is missing or not base64). A response with no `grpc-status` is `Unknown`. An HTTP status other than 200 maps as gRPC's table does: 400 `Internal`, 401 `Unauthenticated`, 403 `PermissionDenied`, 404 `Unimplemented`, 429, 502, 503 and 504 `Unavailable`, any other `Unknown`, with the message "the server answered with HTTP status N". A request that got no response (`http2`'s `Err`: the connection failed or closed, the stream was reset, the server is going away) is `Unavailable` with that error's text. A successful status whose body is not exactly one message is `Internal` saying why ("the response holds no message", "the response holds more than one message", "the response's message is cut short: 2 of 9 bytes", "a message is compressed, and no `grpc-encoding` says how"), as is a message that does not decode ("the response does not decode: ...", protobuf's error).
- `grpc.frame(msg)` frames a message and `grpc.unframe(body)` reads the one message of a response's body, with the errors above, or "the response's message is compressed", as it does not decompress. `grpc.decode_message(s)` percent-decodes `grpc-message` text, keeping a `%` not followed by two hex digits as it is, and `grpc.encode_message(s)` percent-encodes it as a server sends it (every byte outside printable ASCII, and `%`). `grpc.timeout(ms)` is the `grpc-timeout` value for a deadline.
- Streaming calls, for methods that stream either way or both: `c.open(path, metadata = []) -> Result[Stream, Status]` starts one, with the headers `call` sends, and `c.open_within(clock, ms, path, metadata = [])` with a deadline for the whole call (`grpc-timeout`; a send or receive still waiting when it passes is `DEADLINE_EXCEEDED`). `s.send(msg: Bytes)` sends one message as bytes, encoded by the caller, `s.close_send()` says there are no more, and `s.recv()` (on a `mut` stream) is the next message from the server, or `None` once the server ended the call with OK; any other status is `Err` with it, read as `call` reads one, and an HTTP status other than 200 maps as for `call`. `s.headers()` and `s.trailers()` are the server's metadata before and after its messages. `s.end()` is done with the call, cancelling it if the server has not ended it; call it once done, however the call went. A message larger than `grpc.max_message()` (4 MB) is `RESOURCE_EXHAUSTED`, and a call that ends partway through a message `INTERNAL`.
- Typed streams: `s.send_message(msg: T) -> Result[(), Status]` is `s.send(protobuf.encode(msg))`, and `s.recv_message() -> Result[Option[T], Status]` (on a `mut` stream) is `s.recv()` with the message decoded as `protobuf.decode` decodes it; a message that does not decode is `INTERNAL` ("the response does not decode: ...", protobuf's error), as for `call`. The compiler writes them for each type `T` they are used with, as it writes `call`: `T` is a struct with `@field` numbers, known where the method is used, from the argument for `send_message` and usually from the result's type for `recv_message` (`let next: Option[Note] = s.recv_message()?`); otherwise the use is E0212, naming the method: "`grpc.Stream.recv_message` needs to know the type it converts here, and it is not known yet" (or "it is the type parameter `T`"), with the note "say the type: `let m: Option[Note] = s.recv_message()?`" (for `send_message`, "convert where the type is known"), and "`grpc.Stream.send_message` cannot convert `Bare`: field `id` of `Bare` has no `@field` number" for a type with no protobuf form. The bytes methods are unchanged, and the two may be mixed on one stream.
- A server is a list of methods: `grpc.method(path, run: fn(mut ServerCall) -> Result[(), Status])` for any kind, and `grpc.unary(path, run: fn(Bytes, List[http.Header]) -> Result[Bytes, Status])` for one message in and one out. `grpc.serve_forever(server, listener, methods)` accepts connections and serves each in a task of its own within the `http2.Server`'s limits, each call in a task of its own; `grpc.serve_conn(server, conn, methods)` serves one connection, and `grpc.handler(methods)` is the function `http2.serve_calls` takes. A call ends with the status its function returns: OK for `Ok(())`, or the `Status` of `Err` with its message percent-encoded and its details base64-encoded. A path no method has is `UNIMPLEMENTED` ("unknown method PATH"); a request that is not a POST of `application/grpc` (or `application/grpc+...`) is answered HTTP 415. A function that panics resets the stream (INTERNAL_ERROR).
- `grpc.serve_until(server, listener, stop, methods) -> Result[(), IoError]` is `serve_forever` until `stop` closes, through `http2`'s `serve_calls_until`: new calls are refused (GOAWAY, then REFUSED_STREAM, so a client may make them again elsewhere), calls under way finish, and what is left after the server's `stop_ms` is cancelled. A streaming method with no end of its own captures `stop` and ends there.
- `grpc.serve_raw(server, listener, methods: List[grpc.Raw])` serves unary methods through `http2.serve_raw`: each call is answered by the task that reads its connection, one after another, which is several times faster for a method that answers without waiting, and wrong for one that waits. Such a method is `grpc.raw(path, run: fn(Bytes, http2.Raw) -> Result[Bytes, Status])`, given the request's message and the request itself, for its metadata (`r.header(name)`). Statuses, unknown paths and requests that are no gRPC calls are answered as by `serve_forever`; a function that panics is an HTTP 500. `grpc.serve_raw_conn(server, conn, methods)` serves one connection, `grpc.serve_raw_until(server, listener, stop, methods)` stops cleanly, and `grpc.raw_handler(methods)` is the function `http2.serve_raw` takes.
- `ServerCall`: `c.path`, `c.metadata` (the request's headers) and `c.header(name)`; `c.recv()`, the client's next message or `None` once it sent its last; `c.send(msg)`; `c.send_headers(metadata = [])`, the response's headers with metadata, before the first message (`send` sends them without metadata when it was not called); and `c.deadline_ms()`, the client's `grpc-timeout` as an `Int[ms]`, or `None`. Once the client has gone, `send` and `recv` are `CANCELLED`. Typed, as a stream's: `c.send_message(msg: T) -> Result[(), Status]` is `c.send(protobuf.encode(msg))`, and `c.recv_message() -> Result[Option[T], Status]` is `c.recv()` decoded, a message that does not decode being `INVALID_ARGUMENT` ("the request does not decode: ...", as `grpc.decode_request` gives); the compiler writes them for each `T`, with the same E0212s as a stream's, naming `grpc.ServerCall.send_message` and `grpc.ServerCall.recv_message` (the note says `c.recv_message()`). `grpc.fail(code, message)` makes a status to end a call with, and `grpc.decode_request(protobuf.decode(b))` turns a request that does not decode into `INVALID_ARGUMENT`.
- **Compression** is gzip, the one every gRPC library has. `c.gzip()` is the client with its messages compressed (`grpc.connect(net, address)?.gzip()`), those of its streams included; every client says that it reads gzip (`grpc-accept-encoding`), so answers may come compressed without it. A server answers a client that compresses in kind, `grpc.serve_raw` too; `c.gzip()` on a `ServerCall`, before the first message, compresses the answers of a call whose client reads gzip and returns whether they will be, and `m.gzip()` on a `Method` does that for each of its calls. A message of 64 bytes or less, or one that gzip does not make smaller, goes as it is. One that comes compressed may be `max_message()` bytes long once it is not, else `RESOURCE_EXHAUSTED`; one compressed with something else is `UNIMPLEMENTED` ("a message is compressed with `zstd`, and only gzip is known here", and the server names gzip in `grpc-accept-encoding`), and one whose sender did not say with what (`grpc-encoding`), or that does not read, is `INTERNAL`.
- **Typed methods.** `grpc.typed(path, run: fn(Req, List[http.Header]) -> Result[Resp, Status], protobuf.of(), protobuf.of())` is `grpc.unary` with the messages decoded and encoded; the two `protobuf.of()` (`protobuf` above) are the types that `run` takes and gives. A request that does not decode is `INVALID_ARGUMENT`. Such a method also knows what it takes, for reflection. `m.describe(req, resp, takes_many = false, sends_many = false)` says that of a method made another way, with two `protobuf.Of` values, and whether the client or the server sends any number of messages.
- **Health.** `grpc.health()` keeps what a server says about its health, and `health.methods()` are the methods of `grpc.health.v1.Health` that tell it (`Check`, `Watch` and `List`), to serve beside the others: `methods + health.methods()`. A Kubernetes probe asks it with `grpc: { port: 50051 }`. The server as a whole, whose name is `""`, serves from the start; `health.set("shop.Users", false)` sets one service by name, and tells those who watch it. A name never set is `NOT_FOUND` to `Check` and `SERVICE_UNKNOWN` to `Watch`. `health.stop()` says from then on that nothing serves and ends the calls that watch, with `UNAVAILABLE`. A server that `serve_until` stops needs it, as a call that watches never ends by itself: `g.go(|| { let _ = stop.recv(); health.stop() })`, where `stop` is a channel that closes. `c.healthy(service = "") -> Result[Bool, Status]` asks from the client's side.
- **Reflection.** `methods + grpc.reflection(methods)` also serves gRPC's reflection, `v1` and `v1alpha`, from which `grpcurl`, Postman and others learn a server's methods and their messages without `.proto` files. A method made with `typed` or given a `describe` is told in full; of the others only the service is listed. The descriptions are made from the Limen types: a file `shop.proto` for each package `shop`, with a struct as a message of its name, its fields and numbers, an `Option` as `optional`, a `Map` as a `map` and an `Option` of an enum with values as a `oneof`, whose variant `PhoneNumber` is `phone_number`. A variant `Paid` of an enum `Phase` is `PHASE_PAID`, unless all of its variants are in capitals, and an enum with no variant numbered 0, which proto3 needs, gets `PHASE_UNSPECIFIED`. Two different types of one name become `Item` and `Item2`. A server that has its `.proto` files passes `files`, a list of descriptor sets as `protoc --include_imports --descriptor_set_out` writes them (`embed_bytes`), and what those hold is told as it stands there. Whoever can call the server sees its methods, so leave it out where that is not wanted.
- **Balancing.** `grpc.balance(net, clock, targets: List[Str], tls = true, health = None) -> Client` is a client that spreads its calls over several servers, in turn: one connection to each address that each `"host:port"` in `targets` has. A name with an address for each server, such as a headless Service in Kubernetes, is what it is for; a plain Service has one address, and `connect` stays with the one pod that its connection reached. All that a client does works on it.
  - It cannot fail: nothing is connected until the first call. A call waits, within its deadline, up to 5 seconds for the names and 5 for a first server; when none can be reached it is `UNAVAILABLE`, saying why ("no server can be reached: users.shop:50051 at 10.1.2.3: Connection refused (and 2 more)").
  - Names are looked up again every 30 seconds, and 5 seconds after the last time when a connection is lost. A server whose name no longer has it gets no new calls, and those under way finish. While a lookup fails the servers known stay.
  - A server that cannot be reached is tried again after 1 second, then 2, 4 and 8, and every 10 from there on; once a second while no other is up. A connection that is lost is made again at once.
  - A call that a server did nothing with (`http2.unprocessed`: it was stopping, or refused the stream) is made again on another, so a rolling update of servers that stop with `serve_until` loses no calls. A call whose connection breaks is not: the server may have done it.
  - With `health: Some("")`, or the name of a service, the client watches each server's health and gives no calls to those that say that they do not serve. A server without health checks counts as healthy.
  - The connections, for each server's TLS certificate as for the capability, are to the name in `targets`: a program needs `net=users.shop:50051`, not the addresses.
  - This upkeep is done by the calls, so that no task is left running: one of them waits now and then for a lookup or a connection, for 1 second of each at most while another server is up. `c.tend(stop)` does it in a task of its own until `stop` closes or gives a value, `g.go(|| users.tend(stop))`, and also notices changes while there are no calls.
  - `grpc.balance_by(net, clock, find: fn() -> Result[List[Str], IoError], tls = true, health = None)` asks `find` for the targets, each time that names are looked up: for servers listed somewhere else, such as a Service's EndpointSlices.
- Not yet: retries of calls that a server may have done, other ways to choose a server than in turn (by load, by locality), xDS, and other compressions than gzip.

### websocket

WebSockets (RFC 6455), written in Limen over a `Conn`.

- A server upgrades a request: `websocket.accept(r, conn, protocols = [], compress = false)` takes the request and connection `http.serve_stream` gives a handler, answers 101 with the `Sec-WebSocket-Accept` the protocol asks for, and returns the server's `Socket`. A request that is not an upgrade (see `websocket.is_upgrade(r)`) gets 400 and is an `Err`. An upgraded connection runs as long as both ends like, so serve it with `http.serve_stream`, not a `Server`, whose time limits would close it. `protocols` are those the server speaks (`Sec-WebSocket-Protocol`): the first that the client offers is the one used.
- A client connects: `websocket.connect(net, rand, "ws://host:port/path", headers = [], protocols = [], compress = false)`, or `wss://` over TLS with the certificate checked. It checks the server's `Sec-WebSocket-Accept`, and masks every frame with a random key from `rand`, as the protocol requires of clients. `headers` go with the request, such as an `Authorization`, and `protocols` are offered to the server, the best first; one it did not get offered is an `Err`. `ws.protocol()` is the one in use at either end, `""` for none.
- `websocket.open`, with the arguments of `connect` (`through` among them, for a proxy), is for a client to which it matters why a server refused: it gives `Result[websocket.Answer, IoError]`, `Opened(ws)` or `Refused(response)`, an `http.Response` with the first 64 KB of its body.
- With `compress: true` messages are compressed (permessage-deflate, RFC 7692) when the other end does it too, as browsers do; otherwise they go as they are, and nothing else changes. One of less than 128 bytes, or that gets no smaller, is sent as it is. Each message is compressed by itself (`server_no_context_takeover; client_no_context_takeover`), so an open connection takes no memory for it. `max` counts what a message decompresses to. It takes processor time, some 30 µs for 1 KB of JSON that becomes a quarter as large, so it is for slow networks and large messages; leave it off where a message shows a secret beside what somebody else chose, as for `http.compressed`.
- `ws.send(text)`, `ws.send_bytes(data)`, `ws.ping(data = "")` and `ws.close(code = 1000, reason = "")` send; each is `Result[(), IoError]`. Tasks may send on one socket at once, and while another receives: each message goes out whole, and the others wait. An end sends one close, so closing again does nothing. `ws.cut()` ends the connection at once, without the closing handshake.
- Receiving is a fold: `websocket.fold_messages(ws, init, f, max = 16_777_216)` hands every message, a `websocket.Message` (`Text(Str)`, `Binary(Bytes)` or `Close(code, reason)`), to `f` with what `f` returned before, until the connection closes, and returns what `f` returned last. On the way it joins fragmented messages, answers pings, ignores pongs, and answers a close (handing it to `f` as `Close`). `f` may send: an echo server sends from inside it. A message larger than `max` bytes is refused as soon as its length is known: the connection closes with 1009 and the fold is an `Err`. So it is when the other end breaks the protocol, which closes the connection with 1002 (reserved bits, an unknown kind of frame, a control frame longer than 125 bytes or in parts, a fragment out of place, a close with a code no peer may send, a client's frame without a mask or a server's with one) or 1007 (text that is not UTF-8, or a message that does not decompress).
- `websocket.messages(ws, max = 16_777_216)` gives them one at a time instead: `let mut m = websocket.messages(ws)`, and `m.next()` waits for the next, `Result[Option[Message], IoError]`, with a `Close` as the last and then `None`. Use this or a fold, not both.
- `websocket.fold_messages_until(ws, stop, init, f, max = 16_777_216)` is `fold_messages` for a server that stops cleanly: when `stop: Chan[()]` closes or gives a value, it sends a close with 1001 and the reason `going away`, and goes on until the other end answers (its answer reaches `f` as `Close`) or closes the connection. Served with `http.server(clock).serve_stream_until(listener, stop, handler)`, the same `stop` closes the listener and ends each socket this way; one whose client never answers is cut off after `stop_ms`.
- `websocket.answer_messages(ws, f: fn(Message, mut Replies), max = 16_777_216)` is `fold_messages` for a function that only answers, without waiting: it sends with `out.send(text)` and `out.send_bytes(data)`, any number of times, and the answers to all the messages one read brought go out in one write. For a client that sends many messages before it looks at the answers this is many times faster than a `ws.send` for each. It returns `Ok(())` once the connection closes. `websocket.answer_messages_until(ws, stop, f, max = 16_777_216)` stops cleanly, as `fold_messages_until` does.

### hex

Binary data as hexadecimal text, two digits per byte, as checksums and keys are written. Pure functions; for a number in hex, `format.hex(n)`.

| Item | Meaning |
| --- | --- |
| `encode(data: Bytes) -> Str`, `encode_upper(data)`, `encode_str(s)` | lowercase (or uppercase) digits: `encode(bytes([1, 171]))` is `"01ab"`; `encode_str` takes the bytes of a `Str` |
| `decode(s) -> Result[Bytes, Str]`, `decode_str(s) -> Result[Str, Str]` | digits in either case; an odd number of digits, or anything else, is an error naming the byte: `hex: not a hex digit at byte 3` |
| `digit(b: Int) -> Int` | the value of one hex digit's byte, in either case, or -1: `digit(97)` (`a`) is 10 |

### base64

Binary data as text of 64 characters, four for every three bytes (RFC 4648). The standard alphabet ends in `+` and `/` and pads with `=`; the URL-safe one ends in `-` and `_`, so the text can go in URLs and file names, and is usually written without padding, as JSON Web Tokens do. Pure functions.

| Item | Meaning |
| --- | --- |
| `encode(data: Bytes) -> Str`, `encode_str(s)` | the standard alphabet, padded: `encode_str("hi")` is `"aGk="` |
| `encode_url(data)` | the URL-safe alphabet, unpadded: `"aGk"` |
| `encode_with(data, url: Bool, pad: Bool)` | either alphabet, padded or not |
| `decode(s) -> Result[Bytes, Str]`, `decode_str(s) -> Result[Str, Str]`, `decode_url(s)` | padding is optional but, if there is any, must be right. Anything outside the alphabet (whitespace included), a misplaced `=`, a lone last character or leftover bits that are not zero is an error naming the byte: `base64: `-` belongs to the URL-safe alphabet at byte 4` |

### hash

Cryptographic hashes of `Bytes`: SHA-256 and SHA-512 (FIPS 180-4) and HMAC (RFC 2104) with them for checksums, signatures and keys, and SHA-1 and MD5 only for formats that still name them (git object ids, TOTP, ETags), since both are broken for security. Digests are `Bytes`; the `_hex` functions give lowercase hex, as `shasum` prints it. Pure functions, written in Limen with 32-bit words in `Int`s; natively SHA-256 runs at about 200 MB/s.

| Item | Meaning |
| --- | --- |
| `sha256(data) -> Bytes`, `sha256_hex(data) -> Str` | the 32-byte digest: `sha256_hex("abc".to_bytes())` is `"ba7816bf...f20015ad"` |
| `hmac_sha256(key, data) -> Bytes`, `hmac_sha256_hex(key, data)` | the MAC of `data` under `key`, any length of key (one over 64 bytes is hashed first, as the RFC says) |
| `sha512(data) -> Bytes`, `sha512_hex(data)`, `hmac_sha512(key, data)` | SHA-512: 64 bytes, all at once only |
| `sha1(data)`, `sha1_hex(data)`, `hmac_sha1(key, data)` | SHA-1: 20 bytes |
| `md5(data)`, `md5_hex(data)` | MD5 (RFC 1321): 16 bytes |
| `blake2b256(data)`, `blake2b256_hex(data)` | BLAKE2b with a 32-byte digest and no key (RFC 7693), what limen.lock records of a dependency's files: `blake2b256_hex("abc".to_bytes())` is `"bddd813c...68d52319"` |
| `sha256_new()`, `sha1_new()`, `md5_new()`, `hmac_sha256_new(key)`, `hmac_sha1_new(key)`, `new(algo) -> Hasher` | a hash computed a piece at a time, fed nothing yet; `algo` is `hash.Sha256`, `hash.Sha1` or `hash.Md5` |
| `h.update(data) -> Hasher` | the hasher fed `data` after what it was fed before: any split of the data gives the same digest. Whole 64-byte blocks are hashed at once, and only an unfinished block's bytes are kept |
| `h.finish() -> Bytes`, `h.finish_hex() -> Str` | the digest (or MAC) of everything fed, as the one-shot function gives it |
| `equal(a, b) -> Bool` | whether two byte strings are equal, in a time that does not depend on where they differ; compare a MAC or token you were given with it, not `==`, so the time taken does not tell an attacker how much of a guess was right |
| `hex(data) -> Str` | bytes as lowercase hex |

```
use hash

fn sign(secret: Str, body: Str) -> Str {
    hash.hmac_sha256_hex(secret.to_bytes(), body.to_bytes())
}

fn verify(secret: Str, body: Str, mac: Bytes) -> Bool {
    hash.equal(hash.hmac_sha256(secret.to_bytes(), body.to_bytes()), mac)
}
```

A `Hasher` is a plain value, like any other: `update` returns the next one and leaves the old one as it was, so data that arrives in chunks is hashed with `h = h.update(chunk)` (which updates in place, as the old value is not used again), and a common prefix can be fed once and finished with different endings. The one-shot functions are a hasher fed once.

```
fn checksum(chunks: List[Bytes]) -> Str {
    let mut h = hash.sha256_new()
    for c in chunks {
        h = h.update(c)
    }
    h.finish_hex()
}
```

### crypto

Encryption and signatures beyond TLS, on OpenSSL as TLS is. The algorithms are fixed, so there is nothing to choose wrong: ChaCha20-Poly1305 for sealing (RFC 8439), Ed25519 for signatures (RFC 8032), X25519 for agreeing a key (RFC 7748) and scrypt for a key made from a password (RFC 7914). Keys are plain `Bytes`; keep secret ones out of logs, since printing shows them. Fresh keys and nonces come from `Rand`, so a function that makes one takes it.

| Item | Meaning |
| --- | --- |
| `key(rand) -> Bytes` | a fresh 32-byte secret key for `seal` and `open` |
| `seal(rand, key, plaintext, associated: Str = "") -> Bytes` | encrypted and authenticated under a fresh random nonce: 12 bytes of nonce, the ciphertext, a 16-byte tag. `associated` is authenticated but not encrypted (a header, a record's id); `open` needs the same |
| `open(key, sealed, associated = "") -> Result[Bytes, Str]` | what `seal` sealed, or an Err when the key or the associated data differs or any byte was changed |
| `encrypt(key, nonce, plaintext, associated = "")`, `decrypt(...)` | ChaCha20-Poly1305 with a nonce you choose, for another program's format; a nonce must never repeat under one key |
| `signing_key(rand)`, `public_key(signing)`, `sign(signing, message) -> Bytes`, `verify(public, message, signature) -> Bool` | Ed25519: a 32-byte secret, its 32-byte public key, 64-byte signatures |
| `agreement_key(rand)`, `agreement_public(private)`, `agree(private, peer_public) -> Result[Bytes, Str]` | X25519: both sides get the same 32-byte secret from their own private key and the other's public key; hash it with what the two sides agreed on before using it as a key. An all-zero result (a bad public key) is an Err |
| `scrypt(password, salt, cost = 15, r = 8, p = 3, size = 32) -> Bytes` | `size` bytes from a password and a salt, slow and using much memory (`128 * r * 2^cost` bytes) on purpose, so that trying many passwords is dear. `cost` is the logarithm of scrypt's N. It runs beside the other tasks, as a blocking call does (section 9), and only as many at once as the program has cores. To check people's passwords use `password` (below) |

A key of the wrong size is a panic where it was passed. The bytes are checked against the RFCs' test vectors.

```
use crypto

fn main(root: Root) {
    let key = crypto.key(root.rand)
    let sealed = crypto.seal(root.rand, key, "a secret".to_bytes())
    root.stdout.print("{crypto.open(key, sealed).map(|b| b.to_str())}")      // Ok("a secret")
}
```

### password

Keeping people's passwords, so that whoever reads the database does not learn them. On `crypto.scrypt`, so it needs OpenSSL.

| Item | Meaning |
| --- | --- |
| `hash_of(rand, password: secret.Secret[Str]) -> Str` | what to keep: text with the settings, a fresh salt and the hash, `$scrypt$ln=15,r=8,p=3$...`, 88 characters |
| `check(kept: Option[Str], password: secret.Secret[Str]) -> Bool` | whether `password` is the one `kept` was made from. `None`, for a name nobody has, takes as long as a wrong password and is false, so the time an answer takes does not tell which names exist. So is text that `hash_of` did not write |
| `outdated(kept) -> Bool` | whether `kept` was made with weaker settings than `hash_of` uses now, or by something else: after a `check` that is true, keep a new `hash_of` in its place |

```
use password
use secret

fn sign_up(rand: Rand, db: sql.Db, name: Str, given: secret.Secret[Str]) -> Result[Int, IoError] {
    db.exec(sql"INSERT INTO users (name, password) VALUES ({name}, {password.hash_of(rand, given)})")
}

fn sign_in(db: sql.Db, name: Str, given: secret.Secret[Str]) -> Result[Bool, IoError] {
    let row = db.query_one(sql"SELECT password FROM users WHERE name = {name}")?
    Ok(password.check(row.flat_map(|r| r.text("password")), given))
}
```

The settings are one of those OWASP gives as a minimum for scrypt: 32 MB and about a sixth of a second for each check. As many run at once as the program has cores (the container's CPU limit, or `LIMEN_THREADS`), so a program with two cores uses up to 64 MB for them however many people sign in; the others wait their turn without holding up other tasks.

### session

Who is signed in: sessions kept in a database, and the cookie that names one. A session holds the user's name or id and nothing else.

| Item | Meaning |
| --- | --- |
| `new(store, rand, clock, lasts: Int[ms] = 7d, secure = true, trusted: List[Str] = []) -> Sessions` | sessions kept in `store`, which end `lasts` after signing in. `secure: false` is for a program served over plain HTTP, also on localhost for Safari (Chrome and Firefox take secure cookies from there); `trusted` are other sites that may post to this one (`"https://admin.example.com"`) |
| `s.setup() -> Result[(), IoError]` | makes the store's table if it is not there. For a program to call when it starts, also when many copies start at once |
| `s.user(r) -> Result[Option[Str], IoError]` | the user signed in on the browser that sent request `r` |
| `s.start(r, user, answer) -> Result[http.Response, IoError]` | signs `user` in: `answer` with a new session's cookie. The browser's old session ends |
| `s.end(r, answer) -> Result[http.Response, IoError]` | signs out: the session ends, and `answer` has the browser forget it |
| `s.end_all(user) -> Result[(), IoError]` | ends the user's sessions on every browser, after a change of password say |
| `sql.sessions(db)`, `postgres.sessions(pool)`, `mysql.sessions(pool)`, `redis.sessions(pool)`, `in_memory()` | stores. The databases keep a table `limen_sessions`; Redis, keys that start with `limen:session`; `in_memory` forgets everyone when the program stops |
| `struct Store { setup, save, find, remove, remove_user }` | functions, for a store of your own |

```
use http
use postgres
use session

fn routes(sessions: session.Sessions, or_500: fn(Result[http.Response, IoError]) -> http.Response) -> List[http.Route] {
    [
        http.on("GET /", |r, p| or_500(sessions.user(r).map(|user| match user {
            Some(name) => http.text(200, "hello {name}"),
            None => http.redirect("/login"),
        }))),
        http.on("POST /logout", |r, p| or_500(sessions.end(r, http.redirect("/login")))),
    ]
}
```

- The browser gets 32 random bytes in a cookie that goes over HTTPS only and that page scripts cannot read. The store keeps their SHA-256, so who reads it cannot sign in with what is there.
- **Other sites' forms.** For a POST, PUT, PATCH or DELETE that another site's page made the browser send (`http.from_other_site`), `user` is `None`, and `start` and `end` answer 403. So forms need no hidden token. A GET is not checked, and must change nothing.
- Each `start` also removes some of the sessions that have expired, so the table does not grow for good.

### idempotency

Requests that can be sent twice and are carried out once. A client that lost its connection cannot know whether its payment went through; with an `Idempotency-Key` in the request, a text of its own for each thing it wants done, it sends the same again, and gets the answer of the first.

| Item | Meaning |
| --- | --- |
| `new(store, clock, who, lasts: Int[ms] = 1d, longest: Int[ms] = 1min, wait: Int[ms] = 10s) -> Keys` | keys whose answers are kept in `store` for `lasts`. `who: fn(http.Request) -> Result[Option[Str], IoError]` says who asks, by a name or id that stays the same when they sign in again |
| `k.setup() -> Result[(), IoError]` | makes the store's table, if it has one and it is not there. Call it when the program starts |
| `route.once(k, redo = false, required = false)` | a route of `api` that goes by them (above) |
| `k.answer(r, report, f, redo = false, required = false) -> http.Response` | the same for any other route: the answer of `f: fn(Option[Str]) -> http.Response`, or the one that was kept. `f` gets what `c.key` is in `api`, and `report: fn(Str)` a line for what went wrong |
| `sql.answers(db)`, `postgres.answers(pool)`, `mysql.answers(pool)`, `redis.answers(pool)`, `in_memory()` | stores. The databases keep a table `limen_answers`; Redis, keys that start with `limen:answer`; `in_memory` forgets everything when the program stops, and is for a program with one copy |
| `struct Store { setup, add, change, find }`, `struct Entry { id, request, version, until, expires, answer }` | for a store of your own |

```
use api
use idempotency
use postgres
use session

let keys = idempotency.new(postgres.answers(pool), root.clock, |r| sessions.user(r))
keys.setup()?
let routes = [api.post("pay", "/v1/payments", shape.of(), shape.of(), |c, p| pay(db, p)).once(keys)]
```

- **A repeat** gets the first answer, status, headers and body, with `Idempotency-Replayed: true`. One that comes while the first still runs, in this copy of the program or another, waits for its answer, and after `wait` gets a 409 with `Retry-After: 1`. A request with no key just runs, or is a 400 with `required`.
- **Who asks.** A key belongs to who sent it, so that nobody gets the answer of somebody else who chose the same one. `None` is nobody, whose request with a key is refused with a 401. Don't name people by a token that changes when it is renewed: the repeat would then be a request of somebody new. For an API with no sign-in it is `|_| Ok(Some(""))`; then whoever knows a key and its request gets the answer.
- **One key, one request.** A key that comes back with another method, address or body is refused with a 422. A key is 1 to 255 bytes, with or without the quotes that the draft of the standard gives it.
- **What failed.** Every answer is kept, a refusal (402) and a 500 too, but a 401, 403, 429 or 503, which say that nothing was done: after those the request may run again. After a 500, a panic, or when the program stopped halfway, nobody knows what was done, so a repeat does not run: it gets the 500, or one that says that the request may have been carried out. `redo: true` has it run again, for a handler that does all or nothing, in one transaction say, or that hands the key on to the service that does the work.
- **How long it takes.** A request that runs for more than `longest` is stopped, and its answer is a 500. Two copies of the program must agree on the time within 30 seconds.
- **When the store fails** before the request has run, it does not run, and the answer is a 500. When it fails afterwards, three times in a row, the sender gets the answer, `report` is told, and a repeat counts as one whose first was cut off.
- The store holds the answers as they were sent: what is secret in them is in the database for `lasts`. Each new key also removes some of the answers that have expired. Redis must not be set to remove keys when it runs full, and forgets the last ones in a crash, so for payments prefer a database.

### schedule

Jobs that run at their times, in one copy of the program at a time. Every copy calls `run`, as the replicas of a Deployment do; they share a table with a row for each job, and no other server is needed.

| Item | Meaning |
| --- | --- |
| `every(each: Int[ms]) -> Plan` | each so often, a second or more, counted from midnight UTC of 1 January 1970: `every(15min.to(ms))` is at :00, :15, :30 and :45. Less than a second panics |
| `cron(line, zone: Option[time.Zone] = None) -> Result[Plan, Str]` | the times of a crontab line, on the clocks of `zone` or in UTC: minute, hour, day of the month, month, weekday. A field is `*`, a number, a range `1-5`, a list `1,15`, and with a step `*/10` or `8-18/2`; months and weekdays also go by their English names' first three letters, and Sunday is 0 or 7. When both the day of the month and the weekday are given (neither starts with `*`), either will do. A line that is none, or that never comes (`0 0 30 2 *`), is an `Err` that says why |
| `plan.next(after) -> Int[ms]` | the plan's first time after `after`: pure |
| `job(name, plan, body: fn(Turn) -> Result[(), dyn Error]) -> Job` | the job `name`, which the table knows it by |
| `struct Turn { due, number }`, `t.stopping() -> Bool` | one run: the time it is for (the first when several went by; the same when the job is tried again after a copy died), which try it is, and whether the program is to stop |
| `run(store, clock, jobs, stop: Chan[()], report: fn(Event), lease = 15s, poll = 1s, grace = 20s)` | runs the jobs until `stop` closes; those under way then have `grace` to end before they are cancelled and put back for another copy. A copy has a job for `lease` at a time and renews it, and reads the table every `poll`. Two jobs of one name panic |
| `struct Event { job, what }`, `e.line()`, `e.is_failure()` | what became of a job, for a log: `Started`, `Finished(took)`, `Failed(why)`, `PutBack`, `Lost`, `NoStore(why)`, and maybe more later |
| `sql.schedule(db)`, `postgres.schedule(pool)`, `mysql.schedule(pool)`, `in_memory()` | stores. The databases keep a table `limen_schedule`, which `(store.setup)()?` makes if it is not there. SQLite's is for a program on one machine, and `in_memory`'s for one copy that may forget |
| `struct Store { setup, read, write }`, `struct Row` | functions, for a store of your own, and a job as the table has it: `(store.read)()?` says when each began and ended last and why it failed |

```
use log
use postgres
use schedule
use time

fn work(root: Root, pool: Chan[postgres.Db], log: log.Logger) -> Result[(), dyn Error] {
    let store = postgres.schedule(pool)
    (store.setup)()?
    let madrid = time.zone(root.clock, "Europe/Madrid")?
    let jobs = [
        schedule.job("forget old carts", schedule.every(15min.to(ms)), |_| {
            postgres.using(pool, |db| db.exec(postgres"DELETE FROM carts WHERE seen < now() - interval '1 day'"))?
            Ok(())
        }),
        schedule.job("nightly report", schedule.cron("0 3 * * MON-FRI", Some(madrid))?, |t| report(pool, t.due)),
    ]
    schedule.run(store, root.clock, jobs, root.signals.stop_requested(), |e| log.info(e.line()))
    Ok(())
}
```

- **At least once.** A copy that has a job says so every third of `lease`. When it dies, its time runs out and another copy runs the job again, with the same `t.due` and a higher `t.number`: what must not be done twice goes by `t.due`, as a key in a table or the name of a run of the `workflow` package. After 5 copies in a row died with a job, it waits for its next time.
- **Never beside itself.** The copy that has a job is the only one that runs it. One that can't renew it in time, because it was frozen or lost the database, cancels it at its next wait. (A copy that was frozen does so when it wakes up, so for that moment two may be at it.) A job that keeps a core busy without ever waiting reaches such a point at its loops' checkpoints (section 10).
- **Times that go by** while a job runs, or while no copy is up, count as one: it runs once, late. A job that the table does not know yet waits for its next time.
- **A job that fails** (`Err` or a panic) has had its turn and waits for its next time. For one that should be tried again, start a workflow from it.
- **A new version of the program** that changes a job's plan gives it its next time by the new one. Copies of the older version still running leave that job alone.
- **When clocks change.** A job whose time clocks go forward over runs the moment they do, and one whose time comes twice runs the first time. A line whose hour starts with `*` goes by the hours that pass, so it skips the hour that is not there and runs in both that are.
- The copies go by the database's clock; SQLite's and `in_memory`'s go by the program's.

### jwt

JSON Web Tokens (RFC 7519), the sign-in tokens of APIs: who somebody is and until when, signed, so that a service can check one without asking anybody. It signs them, and checks your own and those of a provider (Auth0, Keycloak, Google, Entra, a Kubernetes cluster) against the keys it publishes. All but `HS256` need OpenSSL. For people signing in to a website, `session` is the better choice: a session can be ended, and a token counts until it ends by itself, so keep `lasts` short.

| Item | Meaning |
| --- | --- |
| `enum Algorithm` | `HS256`; `RS256`, `RS384`, `RS512`; `PS256`, `PS384`, `PS512`; `ES256`, `ES384`, `ES512`; `EdDSA` (Ed25519). `algorithm("RS256")` finds one by its name, for settings |
| `hs256(key: secret.Secret[Str], id = "") -> Result[Signer, Str]` | signs with a secret of at least 32 random bytes, which whoever checks has too |
| `ed25519(key: secret.Secret[Bytes], id = "")`, `private_key(algorithm, pem: secret.Secret[Str], id = "") -> Result[Signer, Str]` | signs with a private key: `crypto.signing_key(rand)`, or one in PEM (RSA of 2048 bits or more, or on the algorithm's curve). Others check with its public key. `id` names the key in the tokens; without one it is the public key's thumbprint (RFC 7638) |
| `s.token(clock, subject, issuer, audience, lasts, claims: List[json.Field] = []) -> Str` | a token for the user `subject`, made by `issuer` for the service `audience`, that ends after `lasts`. `claims` is what else it says, which anyone can read: it is signed, not encrypted |
| `s.sign(claims: json.Value) -> Str` | the token that says just that |
| `keys_of(signers)`, `public_key(algorithm, pem)`, `key_set(text)` | `Keys` to check with: those of your own signers, one public key in PEM, or a JWK set's (RFC 7517). The last two are Results |
| `provider(net, clock, issuer, plain = false) -> Keys` | the keys of a provider of OpenID Connect, whose `/.well-known/openid-configuration` says where they are |
| `fetched(net, clock, url, plain = false)`, `fetched_by(clock, ask: fn() -> Result[Str, IoError]) -> Keys` | the keys at a `jwks_uri`, and those that a function of yours gets, from a Kubernetes API server say |
| `published(signers) -> Str` | your signers' public keys as a JWK set, to serve to others. Panics for `HS256`, whose key is secret |
| `checker(clock, keys, allowed: List[Algorithm], issuer: Str, audience: Option[Str], leeway = 30s) -> Checker` | lets in tokens that one of `keys` signed with one of the `allowed` algorithms, whose `iss` is `issuer`, whose `aud` has `audience`, and that have not ended. `audience: None` lets in those for any other service too, for providers that name none |
| `c.bearer(request) -> Result[Claims, Refused]`, `c.check(token)` | who sent a request, by its `Authorization: Bearer`, and what a token says |
| `struct Claims { subject: Option[Str], issuer, audience: List[Str], expires: Int[ms], all: json.Value }` | with `get(name)` for any other claim and `scopes()` for the names in `scope` or `scp`; `json.from_value(who.all)` reads a type of your own |
| `enum Refused { Missing, Expired, Invalid(Str), Unavailable(Str) }` | with `message()`, `status()` (401, or 503 when the keys could not be fetched) and `response()`, the answer to send, with `WWW-Authenticate` |

```
use http
use jwt

fn routes(tokens: jwt.Checker) -> List[http.Route] {
    [http.on("POST /orders", |r, _| match tokens.bearer(r) {
        Ok(who) if who.scopes().contains("orders:write") => http.text(201, "ordered for {who.subject ?? "nobody"}"),
        Ok(_) => http.text(403, "this token may not order"),
        Err(e) => e.response(),
    })]
}

fn from_provider(net: Net, clock: Clock) -> jwt.Checker {
    let issuer = "https://login.example.com/"
    jwt.checker(clock, jwt.provider(net, clock, issuer), [jwt.RS256], issuer: issuer, audience: Some("orders"))
}
```

- **The token chooses nothing.** Its algorithm has to be one the checker names, and a key works with the algorithms of its own kind only, so a public key is never taken for an `HS256` secret. There is no `none`. Keys inside a token (`jwk`, `x5c`) and addresses of keys (`jku`, `x5u`) are not looked at, and a `crit` header is refused.
- A token without `exp` is refused. So are padding, a header or claims that are not one JSON object, and a request with two `Authorization` headers.
- **Fetched keys** are asked for when the first token comes, and again after an hour, or when a token names a key that is not there, though at most every ten seconds whatever tokens come. One task asks and the others wait, or go on with the keys there are. When the provider does not answer, its last keys count for a day; with none, `Refused.Unavailable`. Secret keys (`oct`), RSA keys below 2048 bits and keys for encryption in a set are left out.
- `fetched` and `provider` take https addresses, and http ones on this machine only (another panics, unless `plain: true` lets it in): who can change the answer can sign tokens. The program needs `net` to each host, and a provider can keep its keys on another (`www.googleapis.com` for `accounts.google.com`).
- To change your own key, check with both, `keys_of([new, old])`, until the old one's last token has ended.

### csv

CSV as RFC 4180 has it: fields separated by commas, quoted with `"` when they hold a comma, a quote (written twice) or a line break, and lines ending in `\n` or `\r\n`. Reading is a little lenient: rows may differ in length (`parse_maps` checks them against the header), blank lines are skipped, and a UTF-8 byte order mark at the start is dropped. Pure functions.

| Item | Meaning |
| --- | --- |
| `parse(text) -> Result[List[List[Str]], Str]` | the rows, each a list of fields: `parse("a,b\n1,\"x, y\"\n")` is `Ok([["a", "b"], ["1", "x, y"]])`. The error names the line, counting the lines inside quoted fields: `csv: line 3: a quoted field is not closed` |
| `parse_with(text, sep)` | the same with another separator, one byte that is not a quote or a line break: `"\t"` for TSV, `";"` |
| `parse_maps(text) -> Result[List[Map[Str, Str]], Str]` | the first row names the fields, and each later row is a map from those names to its fields, in the header's order. A row with another number of fields, or a header naming a field twice, is an error |
| `write(rows) -> Str`, `write_with(rows, sep)` | one line per row, each ending in `\n`; fields are quoted only when they need it (and when they start with a byte order mark, which reading skips at the start of the text), so `parse(write(rows))` gives `rows` back for rows of at least one field |
| `write_maps(header, rows) -> Str` | a header line, then each map's values in the header's order, `""` for a name the map lacks |
| `escape(field) -> Str` | one field as it goes in a line: `escape("a,b")` is `"\"a,b\""` |

### unicode

Text beyond `chars()`, from Unicode 17.0: case folding for comparing text people typed, full upper and lower case, and the normal forms NFC and NFD, so the same text typed two ways compares equal. Pure functions; the tables are generated as functions, so a native program looks a code point up with one `switch` and builds nothing when it starts.

| Item | Meaning |
| --- | --- |
| `code_points(s) -> List[Int]`, `from_code_points(cps) -> Str` | the code points of the UTF-8 text, and back; a malformed byte reads as U+FFFD |
| `fold(s)` | case-folded, the form to compare in when case does not matter: `fold("Straße") == fold("STRASSE")` |
| `upper(s)`, `lower(s)` | the full mappings, which can change the length: `upper("ß")` is `"SS"`, where `Str.to_upper` changes ASCII alone. Per code point, so a final sigma lowers to `σ` |
| `nfd(s)`, `nfc(s)` | taken apart into base characters and combining marks in their canonical order, and put back together into the fewest characters: `nfc("e\u{301}") == "\u{e9}"` |
| `same_ignoring_case(a, b) -> Bool` | `nfd(fold(nfd(a))) == nfd(fold(nfd(b)))` |

There are no compatibility forms (NFKC, NFKD) and no locale rules, such as Turkish dotted and dotless i.

### url

URLs (RFC 3986): parsing one into its parts and back, percent-encoding, and query strings with repeated keys. Pure functions.

| Item | Meaning |
| --- | --- |
| `type Port = Int where 0..=65535` | a port number (section 4, refined types) |
| `struct Url { scheme, user, password, host, port: Option[Port], path, query, fragment }` | `scheme` lowercased, `password` a `secret.Secret[Str]` (below), so a `Url` prints without it, `host` without the brackets of an IPv6 address, `query` without its `?`, `fragment` without its `#`; a part that is not there is `""` (or `None`). `path`, `query` and `fragment` stay percent-encoded as written, since decoding `%2F` would change a path's meaning; `user` and `password` are decoded |
| `parse(s) -> Result[Url, Str]` | an absolute URL or a reference without a scheme (`/a?b`, `//host/x`); a bad scheme, a port that is not a number up to 65535, an unclosed `[`, a `[` or `]` in a host not in brackets, a space in the host or a control character is an error naming the byte |
| `u.to_str()` | the URL as text, `user` and `password` encoded, the password in full; `(parse(s)?).to_str()` gives `s` back for URLs in the usual form, and always text that `parse` reads as the same `Url` (a path starting with `//` gets an empty host before it, `////x`) |
| `u.params() -> Result[List[(Str, Str)], Str]` | the query's pairs, as `parse_query` reads them |
| `resolve(base: Url, ref: Str) -> Result[Url, Str]` | the URL that the reference `ref` names in the document at `base`, as RFC 3986 section 5.2 resolves it (a link's `href` made absolute): a reference with a scheme stands alone, `//host/x` keeps the base's scheme, `/x` replaces the path, `x` and `../x` go from the base's directory, `?q` and `#f` change only the query or the fragment. Dot segments are removed, and `..` stops at the root: with the base `http://a/b/c/d;p?q`, `"../g"` is `http://a/b/g` and `"../../../g"` is `http://a/g`. An error if `ref` does not parse or `base` has no scheme |
| `resolve_str(base: Str, ref: Str) -> Result[Str, Str]` | the same on text: `resolve_str("https://x.org/docs/", "../img/a.png")` is `Ok("https://x.org/img/a.png")` |
| `remove_dot_segments(path) -> Str` | the path without its `.` and `..` segments (RFC 3986 section 5.2.4): `"/a/b/c/./../../g"` is `"/a/g"` |
| `default_port(scheme) -> Option[Port]` | 80 for `http` and `ws`, 443 for `https` and `wss`, 21 for `ftp` |
| `encode(s)`, `encode_path(s)` | every byte but letters, digits and `-._~` as `%XX` (`encode_path` keeps `/` too): `encode("a b&c")` is `"a%20b%26c"` |
| `decode(s) -> Result[Str, Str]` | each `%XX` as its byte; a `%` without two hex digits is an error |
| `parse_query(q) -> Result[List[(Str, Str)], Str]` | the `key=value` pairs in order, repeated keys kept, decoded, `+` as a space (as HTML forms send it); a pair without `=` has the value `""` |
| `build_query(pairs) -> Str` | pairs encoded and joined: `build_query([("q", "a b")])` is `"q=a%20b"` |
| `param(pairs, key) -> Option[Str]`, `param_all(pairs, key) -> List[Str]` | the first value of a key, and all of them |

```
use url

fn main(root: Root) -> Result[(), Str] {
    let u = url.parse("https://example.com:8443/search?q=limen+lang&page=2#top")?
    let q = u.params()?
    root.stdout.print("{u.host} {u.port} {url.param(q, "q") ?? ""}")   // example.com Some(8443) limen lang
    Ok(())
}
```

### compress

Compression with DEFLATE (RFC 1951), raw or in its two wrappers: zlib (RFC 1950), as HTTP's `deflate` and PNG use it, and gzip (RFC 1952), the `.gz` files and HTTP's `gzip`; and with Zstandard (RFC 8878), the `.zst` files and HTTP's `zstd`, which makes the same data smaller in less time. Pure functions over `Bytes`, written in Limen, so they need no C library and behave the same everywhere.

| Item | Meaning |
| --- | --- |
| `gzip(data, level) -> Bytes`, `gunzip(data, max) -> Result[Bytes, Str]` | the gzip format, as `gzip -c` writes it (no file name or time in the header); `gunzip` reads every member of a file made by joining several, and skips a header's name, comment and extra field, checking its CRC if it has one |
| `zlib(data, level) -> Bytes`, `unzlib(data, max) -> Result[Bytes, Str]` | the zlib format: a two-byte header, the stream and an Adler-32. A preset dictionary is not supported (an error) |
| `deflate(data, level) -> Bytes`, `inflate(data, max) -> Result[Bytes, Str]` | a raw deflate stream, without header or checksum |
| `zstd(data, level) -> Bytes`, `unzstd(data, max) -> Result[Bytes, Str]` | the zstd format, as `zstd -c` reads and writes it, with a checksum; `unzstd` reads what any encoder at any level made, frames one after the other too, but not with a dictionary (an error) |
| `deflate_piece(data, level) -> Bytes`, `inflate_piece(data, max) -> Result[Bytes, Str]` | a piece of a deflate stream, for a protocol that sends one message at a time: it ends on a whole byte, with `00 00 ff ff`, and the stream may go on after it. `inflate_piece` reads such a piece, and does not ask for an end |
| `fold_gunzip(more, init, f) -> Result[T, Str]` | a gzip stream that arrives in pieces, decompressed as it comes: `more(offset)` gives the stream's bytes from `offset` on (empty at the end), and each piece of what it holds goes to `f: fn(T, Bytes) -> T` with what `f` returned before, from `init`. Memory stays at about 100 KB however large the data is; every member's CRC-32 and length are checked, as in `gunzip` |
| `crc32_more(crc, data) -> Int` | the CRC-32 of what came before and then `data`, from the CRC-32 `crc` of what came before (0 at the start): `crc32_more(crc32(a), b) == crc32(a + b)` |
| `crc32(data) -> Int`, `adler32(data) -> Int` | the checksums gzip and zlib use: `crc32("abc".to_bytes())` is `891568578` (`0x352441c2`) |

- `level` is a `compress.Level`, `Int where 0..=9`: 0 stores the data as it is, 1 is fastest, 9 compresses most, and 6 is the usual choice. A literal is checked where it is written (`gzip(d, 12)` is E0140), and any other level goes through `compress.Level.from(n)`. Repeats are found with hash chains, as zlib finds them (from level 4 a repeat is put off when the next byte starts a longer one), and each block of about 16,000 symbols is written with Huffman codes made for it, with the fixed codes or stored, whichever is smallest. The result is about the size zlib makes at the same level. The output is the same for the same input and level, in both backends.
- `max` is the most bytes the result may have. Decompressing stops with an error as soon as it would pass it, so a few kilobytes made to expand to gigabytes (a decompression bomb) cost no more than `max` bytes of memory; pass the most you are prepared to hold. A negative `max` panics.
- Decompressing checks everything it reads, and hostile data is an error, never a panic or a read out of bounds: data cut off, a block of the reserved type, a stored block whose length does not match its complement, impossible or incomplete Huffman codes, a code that is not in its code, a distance back past the start, a checksum or length that does not match, bytes after the end. Messages start with `compress:`: `compress: the gzip data's CRC-32 does not match`.
- Natively, compressing runs at about 16 MB/s at level 6 (60 at level 1) and decompressing at about 120 MB/s, a few times slower than zlib's C.

```
use compress

fn main(root: Root) -> Result[(), Str] {
    let page = "<p>hello</p>".to_bytes()
    let packed = compress.gzip(page, 6)
    let back = compress.gunzip(packed, 1048576)?      // at most 1 MB
    root.stdout.print("{packed.len()} {back == page}")
    Ok(())
}
```

`http.request` (and `get` and `post`) ask for gzip and decompress a body sent with `Content-Encoding: gzip`, `deflate` or `zstd` (section 19, http).

### flags

Command-line flags. A program declares what it takes, parses `root.args()` and prints help built from the declarations. Pure: the arguments go in and the help comes back as text.

```
use flags

fn main(root: Root) -> Result[Int, Str] {
    let spec = flags.spec("grep", "Print the lines of FILE that match PATTERN.")
        .flag("ignore-case", "i", "match without regard to case")
        .option("max", "m", "stop after NUM matching lines").value_name("NUM").default("0")
        .positional("PATTERN", "what to look for")
        .rest("FILE", "files to read")
    let p = spec.parse(root.args())?
    if p.help {
        root.stdout.print(spec.help())
        return Ok(0)
    }
    let max = p.int("max")?
    ...
}
```

- Long flags are `--name value` or `--name=value`, and `--name` alone for a boolean flag; short ones are `-m value` or `-mvalue`, and boolean ones combine, `-iv`. Flags and positional arguments may come in any order. After `--` everything is positional, and so is `-` alone and a negative number (`-5`) when no short flag is a digit.
- `-h` and `--help` set `p.help` and skip the other checks, unless the program declares them itself.
- An unknown flag, a flag without its value, a value for a boolean flag, a missing required flag or positional argument, and an argument too many are errors: `flags: unknown flag --nope`. Declaring a flag twice, or `default` with no flag before it, is a bug in the program and panics.

| Item | Meaning |
| --- | --- |
| `spec(program, about) -> Spec` | a spec with a sentence for the help |
| `s.flag(name, short = "", help = "")` | a boolean flag, `--name` and `-short` (`short` may be `""`, or left out: `s.flag("verbose", help: "say more")`) |
| `s.option(name, short = "", help = "")` | a flag with a value; `.default(v)`, `.required()` and `.value_name(n)` after it change it |
| `s.positional(name, help = "")`, `s.rest(name, help = "")` | a required positional argument; any number after them (none without `rest`) |
| `s.parse(args) -> Result[Parsed, Str]` | the flags and arguments given |
| `s.usage()`, `s.help()` | the usage line, and the whole help with every flag, its default and whether it is required |
| `p.bool(name)`, `p.count(name)` | whether a boolean flag was given, and how many times (`-vvv` is 3) |
| `p.get(name) -> Option[Str]`, `p.str(name)`, `p.all(name)` | the last value given or the default; that or `""`; every value given (`--tag a --tag b`) |
| `p.int(name) -> Result[Int, Str]`, `p.float(name)` | the value as a number; an error if it is missing or not one |
| `p.int_as(name, check) -> Result[T, Str]`, `p.str_as(name, check)`, `p.arg_as(name, check)` | the flag's value as a whole number, the flag's value, or a positional argument, handed to `check`, a `fn(Int) -> Result[T, Str]` (or `fn(Str) -> ...`): a refined type's `from`. Its error names the flag: `let port = p.int_as("port", Port.from)?` gives "flags: --port: expected a whole number from 1 to 65535, found 0" |
| `p.arg(name)`, `p.rest()`, `p.args`, `p.help` | a positional argument by name, those after the declared ones, all of them, and whether help was asked for |

Reading a flag that was not declared panics, like reading a missing SQL column.

### log

Leveled logging, one line per message, as text or as JSON, to the `Stdout` or `Stderr` a `Logger` holds, with key-value fields. A Logger is a value: each method returns a new one, so a part of the program adds its own fields without changing anyone else's. Lines carry a timestamp only from a Logger given a `Clock`, so code that logs without one stays free of the time.

```
use log

fn main(root: Root) {
    let l = log.to_stderr(root.stderr).with_clock(root.clock).level(log.Debug)
    let req = l.int("request", 42)
    req.field("path", "/index.html").info("served")
    // 2026-11-14T20:01:02.003Z INFO  served request=42 path=/index.html
    req.float("seconds", 0.25).bool("cached", false).json().warn("slow")
    // {"time":"2026-11-14T20:01:02.004Z","level":"warn","msg":"slow","request":42,"seconds":0.25,"cached":false}
}
```

| Item | Meaning |
| --- | --- |
| `enum Level { Debug, Info, Warn, Error, .. }` | in that order, so `Warn > Info`. It may gain levels, so a `match` on one needs a `_` |
| `to_stdout(out)`, `to_stderr(err)` | a Logger writing text lines of `Info` and above |
| `l.level(min)`, `l.json()`, `l.text()`, `l.with_clock(clock)` | the Logger writing `min` and above, as JSON or text, with timestamps (UTC, ISO 8601) |
| `l.field(key, value)`, `l.fields(pairs)` | the Logger adding fields whose values are text to every line, after the ones it has |
| `l.int(key, n)`, `l.float(key, x)`, `l.bool(key, b)` | the Logger adding a field whose value is an `Int`, a `Float` or a `Bool`: `status=200` in text, and in JSON a number or a boolean, `"status":200`, where `field` writes a string, `"status":"200"` |
| `l.debug(msg)`, `l.info(msg)`, `l.warn(msg)`, `l.error(msg)`, `l.log(level, msg)` | write a line if the level is enabled |
| `l.enabled(level)`, `l.min_level()` | whether a line of that level would be written, to skip building an expensive message; the least level written, as it is now |
| `struct LevelVar`, `level_var(initial) -> LevelVar`, `v.get()`, `v.set(level)` | a level that tasks share and that changes while the program runs (below) |
| `l.level_from(v)` | the Logger reading its least level from the `LevelVar` `v` each time it logs |
| `parse_level(s) -> Result[Level, Str]`, `level_name(level)` | `debug`, `info`, `warn` (or `warning`) and `error`, ignoring case, for a `--log-level` flag |
| `l.render(time: Option[Int], level, msg) -> Str` | the line the Logger would write, with its format and fields, without writing it and whatever its level: for tests and other destinations |
| `format_line(format, time: Option[Int], level, msg, fields) -> Str` | the same from the parts, with fields whose values are text |
| `to(write: fn(Str)) -> Logger` | a Logger handing each line, without its newline, to `write`: a list a test reads, a socket |
| `to_file(fs, path) -> Logger` | a Logger appending each line to the file `path` (below) |
| `to_records(take: fn(Record)) -> Logger` | a Logger handing each message to `take` as a `Record`, its parts apart, for a destination with fields of its own (`otlp`) |
| `l.tee(take: fn(Record)) -> Logger` | the Logger also handing each message it writes, at its level, to `take` |
| `struct Record { time: Option[Int], level, msg, fields: List[Field] }`, `struct Field { key, value: Str, bare: Bool }` | a message as `to_records` and `tee` hand it over; `bare` marks a field given with `int`, `float` or `bool` |
| `rec.line(format) -> Str`, `l.record(time, level, msg) -> Record` | the line a Logger of that format would write for a record; the record a Logger would hand over |

**Other destinations.** `to(write)` calls `write` in the task that logs, so lines from many tasks can come at once; a `write` that must not be called by two at once should send on a channel. `to_file(fs, path)` opens the file for each line and appends the line and its newline, so a file moved away (logrotate) is started again at the next line; a line that cannot be written is lost rather than stopping the program. `tee` keeps the Logger's own destination and adds one: `log.to_stderr(err).json().tee(logs.sink())` writes JSON lines to Stderr, for `kubectl logs`, and hands the same messages to an OTLP log buffer. A Record's `time` is epoch milliseconds from the Logger's Clock, `None` without one.

In text, the message's line breaks and other control characters are escaped, so a message is always one line, and a value that is empty or holds spaces, quotes or `=` is quoted. A `Float` is written as `to_str()` writes it (`0.25`, `3.0`, `1.5e+21`); JSON has no NaN or infinity, so those three are the strings `"nan"`, `"inf"` and `"-inf"`.

**A level set at run time.** `l.level(min)` is part of the Logger's value, and a Logger is copied wherever it goes: a task that was handed one keeps the level it was made with, whatever anyone does to another copy later. To change the level of a running service, share the level instead. `log.level_var(log.Info)` makes a `LevelVar`, which is shared, not copied, as a channel is; every Logger made with `l.level_from(v)`, every Logger made from one of those by adding fields, and every copy a task holds reads `v` each time it logs, so one `v.set(log.Debug)`, from an admin route or a task that watches a file, is seen by all of them from the next line on.

```
let v = log.level_var(log.Info)
let l = log.to_stderr(root.stderr).json().level_from(v)
// handed to every connection's task, with fields of its own:
l.int("conn", id).debug("accepted")      // not written
v.set(log.Debug)                         // in any task
l.int("conn", id).debug("accepted")      // written
```

Reading the level is one atomic load. `l.level(min)` on such a Logger goes back to a level of its own. A Logger holds only the reading half of the `LevelVar`: code handed a Logger logs at the shared level and cannot change it, and only code handed the `LevelVar` itself can `set` it. A `LevelVar` is no capability and needs no grant: `limen caps` shows a function taking one as `pure itself, runs callbacks (via log.LevelVar.read)`.

A function taking a Logger takes the capabilities it holds, so `limen caps` shows them, `Stderr (via log.Logger.sink.ToStderr)`, with `+ callbacks`, since the Logger may read a shared level or hand its lines to a function. Make a Logger with `to_stdout`, `to_stderr`, `to`, `to_file` or `to_records`; its fields are private.

### metrics

Counters, gauges and histograms that many tasks update at once, kept in a registry that writes them in the Prometheus text format, with a route that serves it from an `http` server and a wrapper that measures a server's routes.

```
use http
use metrics

fn main(root: Root) -> Result[(), IoError] {
    let reg = metrics.registry()
    let jobs = reg.counter("jobs_total", "Jobs finished.")
    let failed = reg.counter_vec("jobs_failed_total", "Jobs that failed, by reason.", ["reason"])
    let took = reg.histogram("job_duration_seconds", "How long a job ran.", metrics.default_buckets())

    jobs.inc()
    failed.labels(["timeout"]).inc()
    took.observe(0.25)

    let api = reg.instrument(root.clock, routes()) + [reg.route()]      // GET /metrics
    let l = root.listen.on("127.0.0.1:8080")?
    Err(http.server(root.clock).serve_forever(l, |r| http.route(r, api)))
}
```

| Item | Meaning |
| --- | --- |
| `registry() -> Registry` | an empty registry |
| `reg.counter(name, help) -> Counter`, `c.inc()`, `c.add(n: Int)`, `c.value() -> Int` | a number that only goes up; a negative `n` panics |
| `reg.gauge(name, help) -> Gauge`, `g.set(x: Float)`, `g.add(x)`, `g.inc()`, `g.dec()`, `g.value() -> Float` | a number that goes up and down |
| `reg.histogram(name, help, bounds: List[Float]) -> Histogram`, `h.observe(x: Float)` | values counted into buckets that end at `bounds`, with their sum; a bucket for everything above the last bound is always there |
| `h.count() -> Int`, `h.sum() -> Float`, `h.buckets() -> List[Int]` | how many values were observed, their sum, and for each bound how many were that or less |
| `reg.counter_vec(name, help, labels: List[Str]) -> CounterVec`, `reg.gauge_vec(name, help, labels)`, `reg.histogram_vec(name, help, labels, bounds)` | the same with label names: one series for each list of label values |
| `v.labels(values: List[Str])` | the `Counter`, `Gauge` or `Histogram` for these label values, in the order of the label names, made at zero the first time they are asked for |
| `default_buckets()`, `linear_buckets(start, width, count)`, `exponential_buckets(start, factor, count)` | bounds: 5 ms to 10 s for a duration in seconds (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10), `count` bounds `width` apart, and `count` bounds each `factor` times the one before |
| `reg.render() -> Str` | every metric in the Prometheus text format (below) |
| `reg.response() -> http.Response`, `content_type()` | `render`'s text as a 200 response with its Content-Type, `text/plain; version=0.0.4; charset=utf-8` |
| `reg.route(path = "/metrics") -> http.Route` | a route answering GET `path` with `reg.response()` |
| `reg.instrument(clock, routes) -> List[http.Route]` | `routes` with each handler measured into the registry (below) |
| `c.inc_exemplar(labels)`, `c.add_exemplar(n, labels)`, `c.exemplar() -> Option[Exemplar]` | count, and keep `labels: List[(Str, Str)]` as the counter's exemplar (below) |
| `h.observe_exemplar(x, labels)`, `h.exemplars() -> List[Option[Exemplar]]` | observe, and keep `labels` as the exemplar of the bucket `x` falls in; each bucket's, the last for the values above every bound |
| `reg.render_openmetrics() -> Str`, `openmetrics_content_type()` | every metric in the OpenMetrics text format, with exemplars (below) |
| `reg.response_for(headers) -> http.Response` | the metrics in the format the request's `Accept` asks for: OpenMetrics when it names `application/openmetrics-text`, else `response()`'s; `route` answers with it |
| `reg.gauge_fn(name, help, read: fn() -> Float)`, `reg.counter_fn(name, help, read: fn() -> Float)` | a gauge or a counter with one series, read from `read` at each scrape and each export |
| `reg.runtime()` | the program's own metrics (below) |
| `reg.collect() -> List[Metric]` | every metric as it is now: `Metric { name, help, kind, labels, bounds, samples: List[Sample] }`, `Sample { labels, point: Point, exemplars }`, `Point` being `Whole(Int)`, `Real(Float)` or `Spread(List[Int], Float)` (a histogram's count per bucket and sum): what `render` writes and `otlp` sends |

**Shared, and cheap to update.** A registry and the metrics made from it are shared, not copied, as a channel is: every copy of a `Counter` counts into the same number, from any task, and nothing is lost when many tasks update one at once. A counter is an `Atomic`, a gauge and a histogram's sum a `Float` kept in one, and a histogram's buckets one `Atomic` each, so an update is a few atomic steps of the processor and takes no lock. `labels` finds its series with one map lookup per label and builds nothing; a series a hot path updates is better looked up once and kept, `let ok = hits.labels(["GET", "200"])`. Each list of label values is a series kept for as long as the registry is, so label values should come from a small fixed set (a method, a status, a route pattern), never from what a client sends.

**Nothing new is granted.** None of these types is a capability, and none needs a grant: a registry reaches no file and no socket, and `limen caps` shows a function taking one, or a metric, as `pure itself, runs callbacks (via metrics.Counter.bump)`. They are structs of functions that share the numbers, since a struct cannot hold an `Atomic` (section 4); make them with the functions above, not with literals. Serving the metrics is the program's choice: the registry's route answers only on a listener the program was granted and mounted it on. Only `instrument` takes a capability, the `Clock` it times requests with.

**Names.** A metric name is letters, digits, `_` and `:`, not starting with a digit; a label name is the same without `:`, and may not start with `__`. By convention a counter's name ends in `_total` and a name carries its unit, `_seconds` or `_bytes`. A name that is not one, a label name given twice, a histogram with a label `le`, bounds that do not rise or are not finite, a name already registered in the registry (or one a histogram's `_bucket`, `_sum` and `_count` lines would share), and `labels` given the wrong number of values are bugs in the program and panic, as a malformed pattern does in `http.on`. A registration that panics leaves the registry as it was. `help` is one line for the people reading the metrics; `""` leaves the `# HELP` line out.

**The text format.** `render` writes the metrics in the order they were registered, and the series of each in the order of their label values:

```
# HELP jobs_failed_total Jobs that failed, by reason.
# TYPE jobs_failed_total counter
jobs_failed_total{reason="timeout"} 1
# HELP job_duration_seconds How long a job ran.
# TYPE job_duration_seconds histogram
job_duration_seconds_bucket{le="0.005"} 0
...
job_duration_seconds_bucket{le="0.25"} 1
...
job_duration_seconds_bucket{le="+Inf"} 1
job_duration_seconds_sum 0.25
job_duration_seconds_count 1
```

A backslash and a line break are escaped in help and in label values (`\\`, `\n`), and a quote in label values (`\"`). A histogram has a `_bucket` line for each bound, counting the values up to it (so each count includes the ones before), one for `le="+Inf"`, a `_sum` and a `_count`. A whole number is written without a point (`le="1"`, not `1.0`), other numbers as `to_str()` writes them (15 significant digits), and NaN and the infinities as `NaN`, `+Inf` and `-Inf`. A metric without labels has its one series from the start, at zero; one with labels has none until `labels` is first called. The numbers are read as the text is written, not all at one moment: a scrape during updates may count an observation in a histogram's buckets whose value is not in its `_sum` yet, while `_count` and the `+Inf` bucket always agree. A value that is NaN is counted in the last bucket and makes the sum NaN.

**Exemplars.** A counter or a histogram can keep the labels of one update beside a series, usually the trace it happened in, so a spike on a graph leads to a trace of a request that made it: `took.observe_exemplar(secs, span.exemplar())`, `span.exemplar()` (in `trace`) being `[("trace_id", ...), ("span_id", ...)]`. A counter keeps the last exemplar given, a histogram the last for each bucket. Label names are label names, and the names and values together are at most 128 characters (`max_exemplar_length()`), as OpenMetrics has it; more panics. Exemplars are written only by `render_openmetrics`, and sent by `otlp`.

**OpenMetrics.** `render_openmetrics` writes what `render` does with OpenMetrics 1.0's differences: a counter's family is named without `_total` and its sample with it (a counter registered as `jobs_total` is `# TYPE jobs counter` and `jobs_total 3`; one registered as `jobs` gets the sample `jobs_total` too), `# TYPE` comes before `# HELP`, a quote in help is escaped, a histogram's bounds are written as floats (`le="1.0"`), an exemplar follows its sample (`jobs_total 3 # {trace_id="4bf9..."} 1`), and the text ends with `# EOF`. Prometheus asks for it, and stores exemplars, when its exemplar storage is on; `route` answers such a scrape with it, and anything else with the Prometheus text format.

**The program's own metrics.** `reg.runtime()` registers, read at each scrape: `limen_tasks` (tasks running now), `limen_tasks_started_total`, `limen_heap_objects` (objects allocated and not yet freed), `limen_allocations_total`, `limen_threads` (threads running tasks), and, named as every Prometheus client names them so dashboards made for those work, `process_resident_memory_bytes`, `process_cpu_seconds_total`, `process_open_fds`, `process_max_fds` and `process_start_time_seconds`. Memory comes from `/proc/self/statm` on Linux and the task's info on macOS, open descriptors from `/proc/self/fd` or `/dev/fd`; what the system cannot say reads as 0. In WebAssembly only the allocations are counted.

**Measuring a server.** `reg.instrument(clock, routes)` returns the routes with each handler wrapped, and registers three metrics:

| Metric | What it holds |
| --- | --- |
| `http_requests_total{method, route, status}` | a counter of the requests answered |
| `http_request_duration_seconds{method, route}` | a histogram, with `default_buckets()`, of the time each handler took, to the millisecond a `Clock` gives |
| `http_requests_in_flight` | a gauge of the requests being answered now |

`route` is the pattern's path as it is written, `/todos/:id`, never the path a client sent, so the number of series is the program's to decide. `method` is the request's method, or `other` for one that is not GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, CONNECT or TRACE, since a client can send any token. A handler that panics counts as status 500, which is what the server answers, and the panic goes on to the server as before. A request no route matches reaches no handler and is not counted; end the list with a route for `/*rest` to count those too. The time is the handler's: reading the request and writing the response are not in it. The three metrics are registered by the call, so measuring two lists into one registry panics: join the lists first. `http.Server` and `http.route` are unchanged, and a route that is not passed through `instrument`, such as the registry's own, is not measured.

### trace

Traces: spans that time the steps of a piece of work, from one service to the next, sent to an OpenTelemetry collector over OTLP. A span crosses services as a W3C `traceparent` header (Trace Context, level 1), and crosses tasks as any value does, captured by the closure the task runs.

```
use http
use trace

fn main(root: Root) -> Result[(), IoError] {
    let tr = trace.tracer(root.clock, root.rand, "shop", [trace.text("service.version", "1.0.0")])
    let net = root.net
    let api = tr.routes([
        trace.on("GET /buy/:item", |r, p, span| {
            let item = p.get("item") ?? ""
            span.set("shop.item", item)
            let stock = span.request(net, "GET", "http://stock:8081/stock/{item}")    // a Client span, traceparent sent
            span.run("reserve", |s| reserve(item))                                     // an Internal span under the request's
            http.text(200, "ok\n")
        }),
    ])
    let stop = root.signals.stop_requested()
    let l = root.listen.on("0.0.0.0:8080")?
    let _ = group g {
        g.go(|| http.server(root.clock).serve_until(l, stop, |r| http.route(r, api)))
        g.go(|| {
            tr.export_until(trace.otlp_http(net, "http://otel-collector:4318"), stop, |e| root.stderr.print("traces: {e}"))
            Ok(())
        })
    }
    Ok(())
}
```

| Item | Meaning |
| --- | --- |
| `tracer(clock, rand, service, resource: List[Attr] = [], max_pending = 2048) -> Tracer` | a tracer for the service `service`, its `service.name`, with more resource attributes; ids come from `rand`, and up to `max_pending` ended spans wait to be sent (a `trace.Capacity`, `Int where 1..`) |
| `testing(clock, service = "test", max_pending = 2048) -> Tracer` | a tracer for tests, which get no `Rand`: ids are counted up from 1 (trace `00000000000000000000000000000001`, span `0000000000000002`, ...), and every trace is sampled |
| `tr.sample(ratio: Float) -> Tracer` | the tracer keeping about `ratio` (0 to 1) of the traces it starts; a ratio outside that panics |
| `tr.start(name) -> Span`, `tr.start_as(kind, name)` | the first span of a new trace, of kind `Internal` or `kind` |
| `tr.start_from(headers, name) -> Span` | a `Server` span continuing the trace in `headers`' `traceparent`, or a new trace when there is none or it does not read |
| `tr.start_under(parent: Option[SpanContext], kind, name) -> Span` | the same from a context already read, as from a queued message's headers with `extract` |
| `s.child(name) -> Span`, `s.child_as(kind, name)` | a span under `s`, in its trace |
| `s.run(name, f: fn(Span) -> T) -> T` | `f` run in a child span, which ends when `f` returns, or as failed (`panicked`) when it panics, the panic going on |
| `s.set(key, Str)`, `s.set_int(key, Int)`, `s.set_float(key, Float)`, `s.set_bool(key, Bool)`, `s.attr(a: Attr)` | set an attribute, in place of one with the same key |
| `s.event(name, attributes: List[Attr] = [])` | something that happened now |
| `s.fail(message)`, `s.error(e)`, `s.succeed()` | the span's status: failed with `message`; failed with `e.message()` and an `exception` event with `exception.message`, for any `Error`; succeeded. The last call wins; a span never told is `Unset` |
| `s.rename(name)` | name the span again |
| `s.link(ctx: SpanContext, attributes: List[Attr] = [])`, `tr.start_linked(kind, name, links: List[SpanContext]) -> Span` | point the span at another span, of another trace or of its own, that it is related to without being its child: the message a consumer handles, the requests a batch gathered; a new trace linked to `links` |
| `s.logger(l: log.Logger) -> log.Logger` | `l` with the span's `trace_id` and `span_id` as fields, so a line and its trace can be found from each other |
| `s.exemplar() -> List[(Str, Str)]` | the span's ids as a metric exemplar's labels |
| `tr.resource() -> List[Attr]` | the tracer's resource as it sends it, `service.name` first |
| `s.end()` | end it now and hand it to its tracer; only the first `end`, of any copy, counts |
| `s.context() -> SpanContext`, `s.trace_id() -> Str`, `s.span_id() -> Str` | its ids, in lowercase hex (32 and 16 digits), to log beside a message |
| `s.recording() -> Bool` | whether it records: its trace is sampled and it has not ended |
| `s.headers() -> List[http.Header]` | `traceparent`, and `tracestate` when the trace came with one, for a request or a call's metadata |
| `text(key, Str)`, `int(key, Int)`, `float(key, Float)`, `bool(key, Bool)` | an `Attr`: `key` and a `Value`, `Text(Str)`, `Whole(Int)`, `Number(Float)` or `Flag(Bool)`; `value.show()` is it as text |
| `trace.on(pattern, handler: fn(http.Request, http.Params, Span) -> http.Response) -> TracedRoute`, `tr.routes(List[TracedRoute]) -> List[http.Route]` | routes whose handlers are given the request's span (below) |
| `tr.instrument(routes: List[http.Route]) -> List[http.Route]` | the same for handlers that do not take it |
| `s.request(net, method, url, headers = [], body = "") -> Result[http.Response, IoError]` | `http.request` in a `Client` span under `s`, which sends its `traceparent` |
| `tr.method(path, run: fn(mut grpc.ServerCall, Span) -> Result[(), grpc.Status]) -> grpc.Method`, `tr.unary(path, run: fn(Bytes, List[http.Header], Span) -> Result[Bytes, grpc.Status])` | `grpc.method` and `grpc.unary`, each call in a `Server` span (below) |
| `s.rpc(path) -> Span`, `s.end_call(r: Result[T, grpc.Status])` | a `Client` span for a call of the gRPC method at `path`: send its `headers()` as the call's metadata, and end it with the call's result |
| `s.call_bytes(client, path, req, metadata = []) -> Result[Bytes, grpc.Status]` | `client.call_bytes` in such a span |
| `parse_traceparent(Str) -> Option[SpanContext]`, `ctx.traceparent() -> Str`, `extract(headers) -> Option[SpanContext]`, `inject(ctx) -> List[http.Header]` | the header read and written by hand, for a transport of one's own |
| `tr.take(n = 1000000) -> List[SpanData]`, `tr.pending() -> Int`, `tr.dropped() -> Int` | up to `n` ended spans, in the order they ended, taken out of the tracer; how many wait; how many were dropped |
| `tr.encode(spans) -> Bytes` | an OTLP `ExportTraceServiceRequest` holding `spans` (below) |
| `otlp_http(net, endpoint = "http://localhost:4318", headers = []) -> Exporter`, `otlp_grpc(net, address = "localhost:4317", tls = false, metadata = []) -> Exporter`, `exporter(send: fn(Bytes) -> Result[(), IoError])` | where spans go: OTLP over HTTP or gRPC, or a function of one's own given each request's bytes |
| `tr.flush(exp) -> Result[Int, IoError]` | send the ended spans, `batch_size()` (512) at a time, and say how many were sent |
| `tr.export_until(exp, stop: Chan[()], failed: fn(IoError), every_ms = 5s)` | flush every `every_ms` until `stop` closes, then once more; errors go to `failed` |

**A span is shared.** Like a metric, a `Span` and a `Tracer` are structs of functions over state that copies share, not values that copy it: an attribute set through one copy of a span is seen by every copy, from any task, and `end` ends the span once, whichever copy calls it first. So a span is passed down to the functions that do the work, as a `Logger` is, and into the tasks they start by capturing it; there is no current span kept anywhere else. What a span records after it ended is ignored, as are its own `end`s after the first. A span holds its tracer, which holds the `Clock` its times come from and, in a closure, the `Rand` its ids come from, so `limen caps` shows a function given one as taking a `Clock`; a tracer reaches no socket until `flush` is handed an exporter, which the program makes from the `Net` it was granted.

**Ids and sampling.** A trace id is 16 random bytes and a span id 8, from `Rand`, written as lowercase hex. `sample(ratio)` decides when a trace starts, with `Rand`, whether it is kept: a span continuing another service's trace follows that service's choice (the `traceparent`'s sampled flag), and children follow their parent. A span of a trace not kept still has ids and sends them, marked not sampled (`-00`), but records nothing and is never handed to the tracer, so its methods cost almost nothing.

**`traceparent`.** `traceparent()` writes `00-TRACE_ID-SPAN_ID-01` (`-00` when not sampled). `parse_traceparent` reads it as Trace Context says: two hex digits of version, not `ff`; version `00` is exactly four parts, a later version may have more after the fourth; a trace id of 32 and a span id of 16 lowercase hex digits, not all zeros; two hex digits of flags, whose lowest bit is sampled. Spaces around it are ignored; anything else is `None`, and a span started from it begins a new trace. `tracestate` is not read, only passed on unchanged to the spans of the trace, and dropped when longer than 512 bytes.

**Servers.** `tr.routes(routes)` returns the routes with each handler run in a span of kind `Server` started by `start_from` on the request's headers, named by the method and the route's pattern as written (`GET /todos/:id`, never the path a client sent), with `http.request.method`, `http.route` (the pattern's path), `url.path` (the path without its query) and `http.response.status_code`, failed (`status 503`) when the answer is a 5xx, and failed as `panicked`, with status code 500, when the handler panics, which the server answers with 500. A 4xx is the client's error and leaves the span's status unset, as OpenTelemetry's conventions have it. `tr.method` and `tr.unary` do the same for gRPC, the span named by the method's path without its first `/` (`helloworld.Greeter/SayHello`), with `rpc.system` (`grpc`), `rpc.service`, `rpc.method` and `rpc.grpc.status_code`, and failed with the status's message when the call ends with one other than OK, or `INTERNAL` (`panicked`) when the function panics.

**Clients.** `s.request` is a `Client` span named by the method, with `http.request.method`, `url.full` and `http.response.status_code`, failed when the answer is a 4xx or 5xx (`status 404`), and as `error` when there is none; a `traceparent` or `tracestate` among `headers` is replaced by the span's. `s.rpc(path)` and `s.call_bytes` name a gRPC call's span and give it attributes as `method` does.

**OTLP.** `encode` writes one `ResourceSpans` with the tracer's resource (`service.name`, then the other attributes, any `service.name` among them left out) and one `ScopeSpans`, its scope named `limen.trace`, holding the spans as opentelemetry-proto's `trace/v1` has them: ids as bytes, the times in nanoseconds (the clock's `now_ns`, as `SpanData`'s `start_ns`, `end_ns` and each `Event`'s `time_ns` hold them), the kind, the attributes, events and links (each with the linked span's ids, `tracestate`, attributes and sampled flag), the dropped counts, the status (code and message), the `tracestate`, and the flags (sampled, and whether the parent is remote). `otlp_http` POSTs it as `application/x-protobuf` to `endpoint` + `/v1/traces` (or to `endpoint` as it is when it ends so), as `OTEL_EXPORTER_OTLP_ENDPOINT` names a collector, with `headers`; an answer that is not a 2xx is `Err(Failed("trace: POST URL answered STATUS"))`. `otlp_grpc` calls `opentelemetry.proto.collector.trace.v1.TraceService/Export` on `address`, over plain TCP (a collector inside a cluster) or TLS, opening a connection for each export so a collector that restarts costs nothing; a status other than OK is `Err(Failed("trace: export to ADDRESS: grpc: ..."))`. Either way a collector's partial success that rejected spans is `Err(Failed("trace: the collector rejected N spans: MESSAGE"))`, and an error on the way says where it was going (`trace: POST URL: ...`), a missing grant staying `Denied`.

**Bounds.** A span keeps 128 attributes, 128 events and 128 links at most (`max_attributes()`, `max_events()`, `max_links()`), as OpenTelemetry's SDKs do, and counts the rest as dropped, which the export says. A tracer keeps `max_pending` ended spans; a span that ends while that many wait is dropped and counted (`dropped()`), so a collector that is down costs that much memory and no more. `flush` sends what is waiting in batches; a batch that fails is dropped, as the SDKs drop one, and its error returned, the spans after it waiting for the next flush.

Metrics and logs go to the same collector through `otlp` (below), and `ep.traces()` gives an `otlp` endpoint as a tracer's exporter.

### otlp

A registry's metrics and a Logger's messages sent to an OpenTelemetry collector over OTLP, as `trace` sends spans, over HTTP or gRPC, from one endpoint for all three.

```
use log
use metrics
use otlp
use trace

fn main(root: Root) {
    let tr = trace.tracer(root.clock, root.rand, "checkout")
    let reg = metrics.registry()
    reg.runtime()
    let logs = otlp.logs(root.clock)
    let l = log.to_stderr(root.stderr).json().with_clock(root.clock).tee(logs.sink())
    let ep = otlp.over_http(root.net, "http://otel-collector:4318")
    let res = otlp.resource_of(tr)
    let stop = root.signals.stop_requested()
    let _ = group g {
        g.go(|| otlp.metrics(reg, root.clock, res).push_until(ep, stop, |e| root.stderr.print("metrics: {e}")))
        g.go(|| logs.export_until(ep, res, stop, |e| root.stderr.print("logs: {e}")))
        g.go(|| tr.export_until(ep.traces(), stop, |e| root.stderr.print("traces: {e}")))
        // ... the service itself, logging with `l` and `span.logger(l)`
    }
}
```

| Item | Meaning |
| --- | --- |
| `over_http(net, endpoint = "http://localhost:4318", headers = []) -> Endpoint` | OTLP over HTTP: each export a POST of protobuf to `endpoint` + `/v1/traces`, `/v1/metrics` or `/v1/logs` |
| `over_grpc(net, address = "localhost:4317", tls = false, metadata = []) -> Endpoint` | OTLP over gRPC, a connection for each export, as `trace.otlp_grpc` |
| `endpoint(send: fn(Str, Bytes) -> Result[(), IoError]) -> Endpoint` | one of one's own, given the signal (`traces`, `metrics` or `logs`) and the request's bytes |
| `ep.traces() -> trace.Exporter`, `grpc_path(signal) -> Str` | the endpoint as a tracer's exporter; the path of a signal's export method |
| `resource(service, attributes: List[trace.Attr] = []) -> Resource`, `resource_of(tr) -> Resource` | what the metrics and logs are of: `service.name` and more attributes; a tracer's, so all three are filed together |
| `metrics(reg, clock, res) -> Metrics`, `m.push(ep) -> Result[Int, IoError]`, `m.push_until(ep, stop, failed, every_ms = 1min)`, `m.encode() -> Bytes` | a registry's metrics, counted from now: send every series as it is now and say how many; push every minute until `stop` closes, then once more |
| `encode_metrics(reg, res, start_ns, now_ns) -> Bytes` | the `ExportMetricsServiceRequest` for the registry at those times |
| `logs(clock, max_pending = 2048) -> Logs`, `b.sink() -> fn(log.Record)`, `b.logger() -> log.Logger` | a buffer of up to `max_pending` log records (an `otlp.Capacity`, `Int where 1..`) waiting to be sent; the function a Logger hands records to (`tee`, `log.to_records`); a Logger writing only there, with the buffer's clock |
| `b.flush(ep, res) -> Result[Int, IoError]`, `b.export_until(ep, res, stop, failed, every_ms = 5s)` | send the records waiting, 512 at a time, and say how many; flush every five seconds until `stop` closes, then once more |
| `b.take(n) -> List[LogData]`, `b.pending()`, `b.dropped()`, `encode_logs(res, records) -> Bytes`, `severity(level) -> Int` | records taken out, for a test; how many wait and were dropped; the `ExportLogsServiceRequest`; a level's severity number |

**Metrics.** Each metric goes as opentelemetry-proto's `metrics/v1` has it, under a scope named `limen.metrics`: a counter as a monotonic cumulative `Sum` (whole numbers as integers), a gauge as a `Gauge`, a histogram as a cumulative `Histogram` with its bounds, its count per bucket, its count and its sum; each series a data point with the label names and values as attributes, counted from when `metrics` was called, and its exemplars, whose `trace_id` and `span_id` labels go as the exemplar's ids and the others as its attributes. Help is the description.

**Logs.** A record goes as `logs/v1`'s `LogRecord` under a scope named `limen.log`: its time (from the Logger's Clock, else none) and the time the buffer got it, its level as a severity (DEBUG 5, INFO 9, WARN 13, ERROR 17) and its name, the message as the body, the fields as attributes (a field given with `int`, `float` or `bool` as an integer, a double or a boolean), and the trace and span ids when the record has `trace_id` and `span_id` fields holding ids, which `span.logger(l)` adds; those two are then not attributes too. A buffer keeps `max_pending` records; one that comes while that many wait is dropped and counted, so a collector that is down costs that much memory and no more. `failed` should log to Stderr, not to the buffer.

**Answers.** As for `trace`: an answer that is not a 2xx, or a status other than OK, is `Err(Failed(...))` saying where it was going; a collector's partial success that rejected some is `Err(Failed("otlp: the collector rejected N data points: MESSAGE"))` (`spans`, `log records`), and a missing grant stays `Denied`. A batch that fails is dropped and its error returned.

### inspect

Where a running program spends its CPU time, what holds its memory, and what its tasks are waiting for, asked of a release build while it does its work, as Go's `net/http/pprof` answers for a Go program:

```limen skip
use inspect

fn main(root: Root) -> Result[(), IoError] {
    let stop = root.signals.stop_requested()
    group g {
        g.go(|| inspect.serve(root.listen, root.clock, stop))
        g.go(|| serve_orders(root, stop))
    }
    Ok(())
}
```

With `--grant listen=127.0.0.1:6060` beside the program's own grants this answers on that address alone, which nothing outside the machine or the pod reaches. In a cluster `kubectl port-forward POD 6060` does, and then:

| Address | Answer |
| --- | --- |
| `/debug/cpu?seconds=10` | the functions that use the CPU, over the next 10 seconds (1 to 300), and the stacks that take the most |
| `/debug/memory` | the functions that allocated what is held in memory now |
| `/debug/tasks?longer=30` | what each task is waiting for, and where, and for how long; only those that have waited for 30 seconds, here |
| `/debug/pprof/profile?seconds=30`, `/debug/pprof/heap`, `/debug/pprof/goroutine` | the same three as `go tool pprof`, Pyroscope and Parca read them, at the addresses they look at in a Go program |

The first three are text to read; `?top=50` shows more functions than 25. Tasks that wait for the same thing in the same place are one entry:

```
Tasks: 20, of which 1 running, 19 waiting and 0 ready to run

3 tasks wait to receive from a channel for 41 s
    orders.next_job
    http.route
    ...
```

The same in the program:

- `inspect.start()` begins to note what is allocated and how long tasks wait. Everything below does it too; call it first in `main`, since what was allocated before is in no report.
- `inspect.serve(listen, clock, stop, address = "127.0.0.1:6060") -> Result[(), IoError]` serves the addresses above until `stop` closes.
- `inspect.routes(clock) -> List[http.Route]` has them for a server the program runs already. They tell how the program is made: not for a server the public reaches.
- `inspect.cpu(clock, time = 10s) -> Result[Report, Str]` watches the CPU for that long; one such report is made at a time, and another is an `Err` meanwhile. `inspect.memory()` and `inspect.tasks(longer = 0ms)` give a `Report` at once.
- `report.text(top = 25) -> Str` and `report.pprof() -> Bytes` (gzip) are its two forms.

What the numbers are:

- **CPU** is sampled 100 times in each second of CPU time a thread uses, while a report is made and at no other time.
- **Memory** is what the program's own values hold, worked out from a sample: about one allocation in each 512 KB of them is noted with its stack until it is freed, so a function that holds a few KB may not show. Task stacks, the memory of C libraries and what the allocator keeps to use again are not in it; the first line of the text has the whole process's.
- **Tasks** are those that have waited at least once since `start`. A task that has never waited and isn't running now is counted in the first line and has no entry. Finding them stops none of them.
- **Names** are the functions', a method's as `Type.method` and a closure's as `main, closure 2` (the second in `main`). A function the C compiler has put into its caller is its caller, and one that ends by calling another may be missing between them. What the runtime does for a function is under `runtime.`, and what a shared library does under its file's name in brackets, `[libc.so.6]`. They are read from the program's own file, which the sandbox lets it read for this; after `strip` there are addresses in their place. A program built for a Linux target (`--target`, `limen deploy`) keeps them and the C libraries' debug information with them, which makes its file about 6 MB larger.

A program that uses the module is compiled for it: its C keeps frame pointers and its runtime can count, which takes a few instructions in a hundred, and the first such build compiles that runtime, which needs a C compiler. A program that doesn't use it has none of this. There are no reports in WebAssembly, on a microcontroller, in a virtual machine's kernel (`--target vm-x86_64`) or in a program compiled by hand from `--emit-c` without `-DLIMEN_INSPECT -fno-omit-frame-pointer`: `cpu` is an `Err`, and the others say so.

### path

Paths with `/` between their parts, as macOS and Linux write them and `Fs` takes them. Everything works on the text alone, without looking at any file, except `walk` and `items`, which list a tree and one directory through an `Fs`, and `write_new` and `make_link`, which make something there.

| Item | Meaning |
| --- | --- |
| `join(a, b)`, `join_all(parts)` | joined with one `/` and cleaned: `join("a/", "../b")` is `"b"`; a `b` starting with `/` is still joined under `a` (`join("data", "/x")` is `"data/x"`), and empty parts are left out |
| `clean(p)` | the shortest path naming the same file by the text: one `/` between parts, no `.` parts, a `..` removing the part before it, no trailing `/`; a `..` at the start of a relative path stays, and `/..` is `/`; `""` is `"."` |
| `dir(p)`, `base(p)` | everything before the last `/`, cleaned, and the last part: `dir("a/b/c.txt")` is `"a/b"`, `base` is `"c.txt"`; `dir("c.txt")` is `"."`, `base("/")` is `"/"` |
| `ext(p)`, `stem(p)`, `with_ext(p, e)` | `".gz"` and `"b.tar"` for `"a/b.tar.gz"`, `""` for a name with no dot or only a leading one (`.bashrc`); `with_ext("notes.md", ".html")` is `"notes.html"` |
| `parts(p)`, `is_absolute(p)` | the parts of the cleaned path, `["a", "b"]` for `/a/b/`; whether it starts with `/` |
| `relative(from, to) -> Result[Str, Str]` | the path from the directory `from` to `to`: `relative("a/b", "a/c/d")` is `Ok("../c/d")`. Both must be absolute or both relative, and `from` cannot climb past more `..`s than `to` |
| `struct Entry { path, is_dir }`, `walk(fs, dir) -> Result[List[Entry], IoError]` | every file and directory under `dir` (`""` for the whole of `fs`), depth first, each directory before what it holds, names sorted. Links are followed, but each directory is entered once (by its real path, `fs.full_path`), so a link back up the tree is listed and not entered again |
| `struct Item { name, size, modified_ms, is_file, is_dir, is_link, is_executable }`, `items(fs, dir, only: Option[List[Str]] = None) -> Result[List[Item], IoError]` | what is directly in `dir` (`""` for `fs` itself), by name; with `only`, just these names, without those that are not there or are no names (`"a/b"`, `".."`). As `Fs.info` tells it, but of a link itself: it is not followed, whatever it leads to. `is_executable`: its owner may run it (always `false` in a test's memory). The directory is opened once, so this is much faster than `Fs.info` on each of its files |
| `write_new(fs, at, text) -> Result[(), IoError]` | makes the file `at`, only if nothing is there, not even a link: of several programs that try at once one makes it and the others get `Err(AlreadyExists(...))`, which is what a lock file needs. The text is on the disk when it returns (`fsync`), so a power cut does not lose it; the system may still have to write down the name |
| `make_link(fs, at, to) -> Result[(), IoError]` | makes a symbolic link with the text `to`, where nothing may be yet. The text can be any path: one that leads out of `fs` is made, and `fs` refuses to follow it as always (a WebAssembly host may refuse an absolute one). Not in a test's memory or `limen eval` |

### uuid

UUIDs (RFC 9562), as 16 bytes written `f81d4fae-7dec-41d0-a765-00a0c91e6bf6`. Version 4 is random; version 7 starts with the time in milliseconds, so ids made later sort later and sit well in a database index. Both take their random bits from `Rand.bytes`, the system's secure generator. A `Uuid` is plain data: compare it, sort it, use it as a map key.

| Item | Meaning |
| --- | --- |
| `struct Uuid` | 16 bytes, read with `to_bytes()` |
| `v4(rand) -> Uuid`, `v7(rand, clock) -> Uuid` | a random one, and a time-ordered one |
| `from_random(random: Bytes)`, `v7_from(ms, random: Bytes)` | the same from bytes you give (16, and 10), with the version and variant bits set; fewer bytes panic |
| `parse(s) -> Result[Uuid, Str]` | 32 hex digits in either case, as 8-4-4-4-12 or without dashes, optionally in braces or after `urn:uuid:`; the error names the byte |
| `u.to_str()` | lowercase, with dashes |
| `u.version()`, `u.time_ms() -> Option[Int[ms]]` | 4, 7, or 0 for `nil()`; the time of a version 7 one |
| `nil()`, `from_bytes(b) -> Result[Uuid, Str]`, `u.to_bytes()` | all zeros; exactly 16 bytes; those bytes, most significant first |

```
use uuid

fn main(root: Root) {
    let id = uuid.v7(root.rand, root.clock)
    root.stdout.print(id.to_str())                       // 01a1dc01-3110-78de-b5ab-5f70bff3dee5
}
```

### bigint

Integers of any size. An `Int` holds 64 bits and arithmetic past them panics (section 5); a `BigInt` grows instead. Arithmetic is methods, `a.add(b)`, and the operators call them (section 5): `a + b * c`, `-a`, `a / b`, `a % b`. Comparison is not a method. A number has exactly one representation, written so that the order of its fields is the order of the numbers, so `==`, `!=`, `<`, `sort()`, `min()`, `distinct()` and map keys all go by value, as for an `Int`: a `BigInt` is plain data, and satisfies `Ordered` and `Key`.

| Item | Meaning |
| --- | --- |
| `struct BigInt` | a number, made with the functions below. Its fields are private; `"{x}"` prints them, so print with `x.to_str()` |
| `from_int(n) -> BigInt`, `zero()`, `one()`, `pow10(n)` | the number `n`; 0; 1; 10 to the power `n` (a negative `n` panics) |
| `parse(s) -> Result[BigInt, Str]` | digits after an optional `+` or `-`, and nothing else: no spaces, `_`, point or exponent. Zeros in front are read. The error names the byte: "bigint: not a digit at byte 2" |
| `x.to_str()` | decimal, `-` before a negative number |
| `x.to_int() -> Option[Int]` | the number as an `Int`, `None` when it does not fit: it never wraps |
| `x.to_float()` | the nearest `Float`, as `parse_float` reads the digits; infinity past the largest |
| `x.add(y)`, `x.sub(y)`, `x.mul(y)` | the sum, the difference and the product, exactly |
| `x.div(y)`, `x.rem(y)`, `x.div_rem(y) -> (BigInt, BigInt)` | as `/` and `%` on `Int` (section 5): the quotient rounded toward zero, the remainder with the sign of `x`, so `q.mul(y).add(r) == x`; -7 by 2 is -3 and leaves -1. A zero `y` panics, `division by zero` |
| `x.pow(n)` | `x` to the power `n`, by squaring; a negative `n` panics |
| `x.neg()`, `x.abs()`, `x.sign()` (-1, 0 or 1), `x.is_zero()`, `x.is_negative()` | |
| `x.cmp(y)` | -1, 0 or 1; what `<` and `==` say |

```
use bigint

fn main(root: Root) {
    let mut f = bigint.one()
    for i in 1..<31 {
        f = f.mul(bigint.from_int(i))
    }
    root.stdout.print(f.to_str())                         // 265252859812191058636308480000000
    root.stdout.print("{f > bigint.pow10(30)} {f.to_int()}")    // true None
}
```

In json, yaml, toml and sql a `BigInt` is a string of its digits, `"265252859812191058636308480000000"`, through its `@encode` and `@decode` functions (json, above): a JSON number is a `Float` to most readers, here included, and would lose digits past the 15th, so a number in its place is refused ("`n`: expected a string, found a number"), and so is a string that is not an integer ("`n`: expected an integer as text, such as \"-12345678901234567890\""). In sql and postgres it is a text column, or one Postgres reads from text, such as `numeric`.

Adding, subtracting, comparing, reading and writing take time in proportion to the digits. Multiplying and dividing are the schoolbook methods (division is Knuth's Algorithm D), the digits of one number times the digits of the other: two numbers of 10,000 digits multiply in about 3 ms and divide in about 5, two of 100,000 in about half a second and two seconds, and there is nothing faster for larger ones. Numbers below 10^18 take a short path through `Int` arithmetic, a fraction of a microsecond an operation.

### decimal

Exact decimal numbers, for money and anything else counted in tenths and hundredths. A `Float` holds 0.1 only approximately, so `0.1 + 0.2 == 0.3` is false; a `Decimal` holds the digits themselves: an integer of any size (the unscaled number, a `bigint.BigInt`) and a scale, how many of its digits come after the point. Adding, subtracting and multiplying are exact. Dividing takes how many decimals to keep and how to round, since a quotient such as 1/3 has no end. Nothing goes through a `Float` except `from_float` and `to_float`.

Arithmetic is methods, as for `bigint`, and `+`, `-`, `*` and `-x` call them (section 5): `(price * qty).round(2, decimal.HalfEven)`. `/` does not, since `div` takes how many decimals to keep and how to round (E0119): write `a.div(b, 2, decimal.HalfEven)`. Comparison is not a method. Limen compares structs field by field unless a type has `eq` and `lt` (section 5), and these would not reach a `Decimal` inside a list or a map key, so a `Decimal` has exactly one representation for each number, written so that the order of its fields is the order of the numbers. `==`, `<`, `sort()`, `min()`, `distinct()` and map keys therefore all go by value, and `1.0 == 1.00`: equality and hashing ignore the scale a number was written with. The price is that a `Decimal` does not remember zeros at the end: `parse("1.50")` is the number 1.5, `to_str()` writes `1.5`, and `to_fixed(2)` writes `1.50`. (Keeping the written scale, as Java's `BigDecimal` does, would make `1.0 == 1.00` false and `total == decimal.from_int(10)` wrong for a total of `10.00`.)

| Item | Meaning |
| --- | --- |
| `struct Decimal` | a number, made with the functions below. Its fields are private; `"{x}"` prints them, so print with `x.to_str()` |
| `enum Rounding` | `HalfEven` (to the nearest, a tie to the even digit: 2.5 to 2, 3.5 to 4; banker's rounding), `HalfUp` (a tie away from zero: 2.5 to 3, -2.5 to -3), `HalfDown` (a tie toward zero), `Down` (toward zero), `Up` (away from zero), `Floor` (toward negative infinity), `Ceiling` (toward positive infinity). It may gain modes |
| `parse(s) -> Result[Decimal, Str]` | digits with an optional point among them, after an optional `+` or `-`, then optionally `e` or `E` and a power of ten from -10000 to 10000: `19.99`, `-0.050`, `.5`, `5.`, `1.5e3`. Every digit is kept, however many. No spaces, `_`, `NaN` or `Infinity`. The error names the byte: "decimal: not a digit at byte 1" |
| `from_int(n)`, `from_bigint(b)`, `zero()` | a whole number |
| `from_unscaled(unscaled: BigInt, scale: Int)` | `unscaled` with its last `scale` digits after the point: 1999 and 2 is 19.99, cents as an amount; a negative `scale` adds zeros |
| `x.unscaled() -> BigInt`, `x.scale() -> Int` | the number as an integer and the digits after the point, the fewest that hold it: 1999 and 2 for 19.99, 15 and 1 for 1.50, 1500 and 0 for 1500 |
| `x.to_str()` | in full, never with an exponent, without zeros at the end: `-0.05`, `1500`, `19.99`. `parse(x.to_str()) == Ok(x)` |
| `x.to_fixed(places)` | with exactly `places` digits after the point, rounded half-even when it has more: `1.50`, `5.00`; a negative `places` panics |
| `x.add(y)`, `x.sub(y)`, `x.mul(y)` | exactly |
| `x.div(y, places, mode)` | the quotient with `places` digits after the point, the rest rounded by `mode`: 1 by 3 to 4 places is 0.3333. A negative `places` rounds to tens, hundreds and so on. A zero `y` panics, `division by zero` |
| `x.round(places, mode)` | at most `places` digits after the point: 2.345 to 2 places is 2.34 half-even and 2.35 half-up; a number with no more digits than that is unchanged. This is other libraries' `quantize`, without the zeros at the end |
| `x.neg()`, `x.abs()`, `x.sign()` (-1, 0 or 1), `x.is_zero()`, `x.is_negative()`, `x.cmp(y)` | |
| `x.to_bigint() -> Option[BigInt]`, `x.to_int() -> Option[Int]` | a whole number, `None` when it is not whole (or does not fit an `Int`) |
| `from_float(f) -> Option[Decimal]`, `x.to_float()` | the decimal `f.to_str()` writes, which is `f` to 15 significant digits, `None` for NaN and the infinities; and the nearest `Float` |

```
use decimal

fn main(root: Root) -> Result[(), Str] {
    let price = decimal.parse("19.99")?
    let total = price.mul(decimal.from_int(3))                       // 59.97
    let each = total.div(decimal.from_int(7), 2, decimal.HalfEven)   // 8.57
    root.stdout.print("{total.to_fixed(2)} {each.to_fixed(2)} {total > each}")
    Ok(())
}
```

In json, yaml, toml and sql a `Decimal` is a string, `"19.99"`, through its `@encode` and `@decode` functions, written as `to_str()` writes it and read as `parse` reads it, so `"1.50"` and `"1.5E0"` are read too. It is a string and not a JSON number so that no reader on the way turns it into a `Float`: a number in its place is refused ("`total`: expected a string, found a number"), and a string that is not a decimal is "`total`: expected a decimal number as text, such as \"19.99\"". In `sql` it is a TEXT column. In `postgres` a `numeric` column already arrives as its text and a text parameter is read by the server as the column's type, so a struct field of type `Decimal` (or `Option[Decimal]`) reads a `numeric` column with `db.all` and writes one with `postgres.values`; a `numeric` that holds `NaN` or `Infinity` is an error naming the column.

A `Decimal` of up to 18 digits takes about a microsecond to add and a few to multiply and divide; larger ones cost what `bigint` costs. A number's size is its digits and its distance from the point: `parse` refuses a power of ten past 10000, so a short text cannot ask for a huge number, but arithmetic does not stop a program from building one.

### shape

What a type is made of, as a value. `@derive(shape)` on a struct or an enum (section 4, Derive) writes a function that returns the type's `shape.Of[T]`, and `shape.of()` gives it where the type is expected. A library takes one as an ordinary argument, so a conversion the compiler does not write (CSV rows, a wire format, a form, a diff) is a generic function in Limen, and one derive on a type serves every such library.

```
use shape
use table                      // a library: examples/table.lmn

@derive(shape)
pub struct User {
    pub name: Str,
    pub age: Option[Int] @key("years"),
}

fn main(root: Root) -> Result[(), Str] {
    let users = [User { name: "Ann", age: Some(41) }, User { name: "Bo", age: None }]
    let text = table.write(users, shape.of())?            // name,years / Ann,41 / Bo,
    let back: List[User] = table.read(text, shape.of())?
    root.stdout.print("{back == users}")                   // true
    Ok(())
}
```

The library's side, which names no type of the program's:

```
pub fn write[T](rows: List[T], s: shape.Of[T]) -> Result[Str, Str] {
    let fields = match s.ty {
        shape.Struct(_, fields) => fields,
        _ => {
            return Err("not a struct")
        },
    }
    let mut lines = [fields.map(|f| f.key)]
    for row in rows {
        match (s.to)(row) {
            shape.Fields(vs) => lines.push(vs.map(cell)),   // cell: a shape.Value as text
            _ => {},
        }
    }
    Ok(csv.write(lines))
}
```

| Item | Meaning |
| --- | --- |
| `struct Of[T] { ty: Type, to: fn(T) -> Value, from: fn(Value) -> Result[T, Str] }` | the shape of `T`: its description; `to`, which takes a value apart; and `from`, which builds one, or says what does not fit, and where in the value ("shape: `users[2].years`: expected an Int, found a Bool"): fields by their keys, a list's items and a tuple's by `[2]`, a map's by their key when it is a `Str`, and what a variant holds by its name. The fields are functions, called as `(s.to)(x)` |
| `of[T]() -> Of[T]` | the shape of the type expected where it is written, which the compiler puts in its place (section 4): `let s: shape.Of[User] = shape.of()`. E0133 where the type is not known, is a type parameter, or has no shape |
| `enum Type` | a type's description: `IntType`, `FloatType`, `Float32Type`, `BoolType`, `StrType`, `BytesType`; `Fixed(Str)`, a fixed-size integer by its name, `"Int32"`; `List(List[Type])` and `Option(List[Type])` with their one item's type, `Map(List[Type])` with its key's and its value's, `Tuple(List[Type])` with its items'; `Simd(List[Type], Int)` with its lane type and its number of lanes; `Struct(Str, List[Field])`, a struct's name and fields; `Enum(Str, List[Case])`, an enum's name and variants (a `Result` is the enum of `Ok` and `Err`); `Again(Str)`, a struct or enum that holds itself, where the description reaches it inside itself: the nearest `Struct` or `Enum` of that name around it; `Refined(Str, List[Type], Limits)`, a refined type's name, its base's type, and what its `where` says; `SecretType(List[Type])`, a `secret.Secret`, with the type of what it hides. The five plain types and the secret end in `Type` because `Int`, `Float`, `Bool`, `Str`, `Bytes` and `Secret` are a `Value`'s variants, and a module's variants share one set of names. It may gain variants, as `Value` may |
| `struct Limits { len: Bool, low: Option[Int], high: Option[Int], pattern: Option[Str] }` | a refined type's `where`: its values, or with `len` their length in bytes, are from `low` to `high`, both included, and match `pattern` as a whole |
| `base(t: Type) -> Type` | a refined type's base, and any other type itself. A refined type's values are its base's, so a library that has nothing to say of ranges matches on `shape.base(t)` |
| `struct Field { name: Str, key: Str, ty: Type, tags: List[Str] }` | a struct's field: its name, its key outside Limen (its `@key`, or its name), its type, and its tags, the strings of its `@tag(...)` in the order written (section 4) |
| `struct Case { name: Str, payload: List[Type], key: Str, tag: Option[Str] }` | an enum's variant: its name, the types of what it holds, its key (its `@key`, or its name), and the member that `@tagged` on its enum names. `case(name, payload)` makes one without either, and `keyed(name, key, tag, payload)` one with them, `tag` being `""` for an enum without `@tagged` |
| `enum Value` | a value taken apart: `Null`, an Option's `None` (its `Some(x)` is `x` itself, or `Given(x)` where `x` is an Option too, so that `Some(None)` is not `None`); `Bool(Bool)`, `Int(Int)` (every integer type), `Float(Float)`, `Str(Str)`, `Bytes(Bytes)`; `Items(List[Value])`, a list, and a map as its entries in order, each `Items([key, value])`; `Fields(List[Value])`, a struct's or a tuple's values in declaration order; `Variant(Int, List[Value])`, an enum's variant by its index, with what it holds; `Secret(secret.Secret[Value])`, a secret, still one, so a library does not write it out without a `reveal()`. It may gain variants |
| `int()`, `float()`, `float32()`, `bool()`, `str()`, `bytes()`, `int8()`, `int16()`, `int32()`, `uint8()`, `uint16()`, `uint32()`, `uint64()` | the shapes of the plain types (a `Float32` is a `Float` value, rounded to the nearest `Float32` when read back). A fixed-size integer read back from an `Int` it cannot hold is an error ("shape: 300 does not fit in Int8"); a `UInt64` above the largest `Int` is the `Int` of the same bits |
| `limited(name, limits, base, check, widen)`, `refined(base, check, widen)` | the shape of a refined type (section 4) from its base's: described as `Refined`, or by `refined` as the base alone, which is a number's with a unit (a distinct type is described as `Refined` too, with no limits unless it has a `where`); taken apart as the base, and built through `check`, the type's `from`, whose error becomes the shape's ("shape: expected a whole number from 1 to 65535, found 0"); `widen` gives a value's base. `shape.of()` writes these |
| `simd_int[N]()`, `simd_int8[N]()` to `simd_uint64[N]()`, `simd_float[N]()`, `simd_float32[N]()`, `simd_bool[N]()` | the shape of a `Simd` of `N` lanes of that type, for the `N` expected: its value is `Items` of its lanes, and reading back a different number is an error ("shape: expected 4 lanes, found 1") |
| `secret_of(item)` | the shape of a `secret.Secret`: built from a `Secret` or from what it hides, and an error does not show what was found |
| `list(item)`, `option(item)`, `map_of(key, value)`, `result(ok, err)`, `tuple2(a, b)`, `tuple3(a, b, c)`, `tuple4(a, b, c, d)` | the shapes of the types made of others, from theirs: `shape.list(shape.int())` is a `shape.Of[List[Int]]`. `shape.of()` writes these calls from the type; a library can write them itself |
| `name(t: Type) -> Str` | the type as Limen writes it: `List[Option[Int]]`, `User` |
| `some(t: Type, x: Value) -> Value`, `held(x: Value) -> Value` | `Some(x)` of an Option that holds a `t`, which is `x`, or `Given(x)` where `t` is an Option; and the other way, what a `Some` taken apart holds |
| `kind(v: Value) -> Str` | what a value is, for a message: "an Int", "fields" |
| `tag(f: Field, word: Str) -> Option[Str]` | what a field's tags say of `word`: `Some("")` for the tag `word`, `Some("12")` for `word=12`, `None` when no tag is `word` or starts with `word=`: `shape.tag(f, "table.skip") != None` |
| `at(step, r)` | `r`, the result of building the part at `step` of a value: an error gets the step before its place |
| `field(name, key, ty)`, `tagged(name, key, ty, tags)`, `case(name, payload)`, `fields(v, n)`, `variant_of(v, holds)`, `again(name, make)` | what a derived shape is built from: a `Field` without tags and one with; a `Case`; the `n` values of a `Fields`, or an error; a `Variant`'s index and values, checked against how many each variant holds; and the shape of a type that holds itself where its shape is already being made, whose `ty` is `Again(name)` and whose conversions call `make()` for the whole shape |

- A `Value` is data and nothing else. A type that holds a function, a capability, a channel or a `dyn` value, at any depth, cannot derive `shape` (E0132), so no authority passes through a shape, and a library that takes a `shape.Of[T]` gains none: `limen caps` shows it as `pure itself, runs callbacks (via shape.Of.to)`, the callbacks being the shape's own functions.
- What the derive writes is ordinary Limen, which `limen derive FILE` prints: for `User` above, `let name = shape.str()` and `let age = shape.option(shape.int())`, then a `shape.Of` whose `ty` is `shape.Struct("User", [shape.field("name", "name", name.ty), shape.field("age", "years", age.ty)])`, whose `to` is `|x: User| shape.Fields([(name.to)(x.name), (age.to)(x.age)])`, and whose `from` takes the two fields back out with `shape.fields(v, 2)?` and builds `User { name: shape.at("name", (name.from)(f[0]))?, age: shape.at("years", (age.from)(f[1]))? }`. An enum's `to` is a `match` giving `shape.Variant(index, [...])`, and its `from` a `match` on the index.
- A shape is built each time `shape.of()` runs: keep it in a variable to use it in a loop. Converting through one is slower than a conversion the compiler writes for the type, since every value passes through a `Value`: a struct of five fields written as JSON text through a shape kept in a variable took about 1.05 times as long as `json.encode` in one measurement, and about 1.35 times with `shape.of()` in the loop.
- `json`, `yaml`, `toml`, `protobuf` and the sql modules do not use shapes: their conversions are written by the compiler for each type, as before.

### prop

What a property test and a fuzz test (section 12) run. A test with `for all` calls it; a program can too.

| Item | Meaning |
| --- | --- |
| `check[T](seed: Int, names: List[Str], s: shape.Of[T], body: fn(T)) -> Str` | runs `body` on `cases()` values of `T` made up from `seed`, growing in size, and on a failure (a panic, caught) makes the value smaller while it still fails. Returns `""`, or what failed: `property failed for xs = [0, 0] (case 24 of 100): assertion failed: 1 != 2`, where `names` name the parts of the value (`T` is nested pairs `(A, (B, C))` for several) |
| `fuzz[T](seed: Int, names: List[Str], s: shape.Of[T], body: fn(T), seeds: List[T]) -> Str` | what a fuzz test runs: `body` on `seeds`, then as `check` does, with the message `fuzz test failed for ...`. It looks further only under `limen test --fuzz`; anywhere else it does no more than this |
| `cases() -> Int` | how many values `check` tries: 100 |
| `written(t: shape.Type, v: shape.Value) -> Str` | a value as Limen writes it, `Point { x: 1, y: 0 }`, `Some("a")`, `map([("k", true)])` |
| `read(t: shape.Type, text: Str) -> Option[shape.Value]` | the value of type `t` that `text` writes as `written` does, or `None` |

- A value is made from a list of choices, each a number below some bound, drawn from the seed. Making it smaller works on the choices: deleting runs of them and lowering each toward 0, keeping a change when the value it makes still fails, so the smallest failing value is found for any type with a shape. A refined type's values are made within its range; one with a pattern is not tried when the text made up does not match. A type that holds itself (`struct Part { parts: List[Part] }`) is made a few levels deep.

### arena

Memory for one piece of work, such as a reconcile, a batch or a parsed document.

| Item | Meaning |
| --- | --- |
| `run[T](f: fn() -> T) -> T` | calls `f` and returns what it returns. The small values `f` makes are kept together, and their memory is reused as one when `f` has returned and none of them is left |
| `forever[T](x: T) -> T` | `x`, kept until the program ends |

```
let report = arena.run(|| summarize(json.parse(body)))
```

- It changes where values are kept, never what they are: a program gives the same results with and without it.
- Nothing has to stay inside, so there is nothing to check. The result, and whatever `f` puts in a `Shared`, sends on a channel or gives a task, lives as long as it is used, and the free memory around it goes to the next arena.
- It is per task: tasks that `f` starts allocate as usual. Calls nest, `f` may wait, and a panic, a cancellation or an early `return` closes the arena on the way out.
- A block over about 500 bytes, such as a long string or a large list's items, is allocated as usual, inside or out.
- `http` and `http2` run each request's handler (`fn(Request) -> Response`) in one. Handlers that hold the connection or the call (`serve_stream`, `serve_calls`) are not, since they may last; they can call `arena.run` for each piece of work.
- It pays off where much is made and then dropped: on a 4-core x86-64 Linux VM, an http handler that parses and rewrites JSON took 18% less CPU time with 200 records and 29% less with 1,000, and as much as before for a small request.
- `forever` is for data made once and read by many tasks, such as a table every request looks things up in. A value several tasks hold is counted with atomic operations, one for each part a task takes or lets go of, and processors that do so at the same time wait for one another. What `forever` returns is not counted, nor freed. It is an ordinary value otherwise: a change copies it first. Parts that other tasks already held are counted as before, so call it where the value is made.

### secret

Passwords, tokens and keys that stay out of logs, errors and panics.

| Item | Meaning |
| --- | --- |
| `Secret[T]` | a `T` that does not show |
| `hide[T](value: T) -> Secret[T]` | the value as a secret: `root.env.get("DB_PASSWORD").map(secret.hide)` |
| `s.reveal()` | the value, an ordinary one again |
| `s.map(f)` | the secret `f` makes of the value |

```
struct Config { user: Str, password: secret.Secret[Str] }

let config: Config = json.decode(text)?
log.info("starting with {config}")    // Config { user: "app", password: *** }
login(config.user, config.password.reveal())
```

- Inside any value that prints, a secret is `***`, whatever its type and length: in a struct, a list, an `Option`, a `dyn` value, or as a type parameter. That covers logs, returned errors, `assert_eq`, and the values a failed `requires` or `ensures` shows, which also leaves out an operand that is a call of `reveal()`.
- By itself in a string it is E0201: `"Bearer {token}"` would send `Bearer ***`, so it says `{token.reveal()}` or does not compile. A tagged string refuses one too (E0151).
- The `json`, `yaml`, `toml`, `sql`, `postgres`, `mysql` and `protobuf` conversions read a secret as they read a plain `T`. When the value is not a `T`, the error names the place and the type and not what was found: `` `password`: expected Str; what was found is not shown, since it is a secret ``. A document that does not parse, or a column of another type than the field's, is the format's own error. Writing a value that holds a secret is E0212. It has a shape, where its value stays a `Secret` (`shape.Secret`); `api` panics at the start for a route that takes or gives one.
- `==` works. For a `Str` or `Bytes` it takes the same time wherever the two differ (their lengths are not hidden), as `hash.equal` does. There is no order, so no `<` or `sort()`, and a secret cannot be a map key (E0201, E0113).
- It guards against showing a secret by mistake, not against the program's own code or machine: a revealed value prints as any other, a debugger or a core dump shows the memory, which is not wiped, and the text a secret was read from is still a plain `Str`.
- `url.Url` keeps its password in one, and a `kube.Client` its token.

### settings

A program's settings, read into a struct when it starts: from environment variables, from a directory with a file for each, as Kubernetes mounts a Secret or a ConfigMap, and from YAML, TOML and JSON files. Everything that is missing or wrong is in one error.

```
use secret
use settings
use shape

type Port = Int where 1..=65535

@derive(shape)
struct Settings {
    port: Port @tag("settings.default=8080"),      // PORT
    workers: Option[Int],                          // WORKERS
    database: Database,                            // DATABASE_HOST, DATABASE_PASSWORD
}

@derive(shape)
struct Database { host: Str, password: secret.Secret[Str] }

fn main(root: Root) -> Result[(), dyn Error] {
    let s: Settings = settings.env(root.env).file(root.fs, "config.yaml", optional: true).read(shape.of())?
    ...
}
```

```
error: settings: 3 are missing or wrong
  PORT: expected a whole number from 1 to 65535, found 99999
  DATABASE_HOST is not set, nor `database.host` in config.yaml
  DATABASE_PASSWORD is not set (it is empty), nor `database.password` in config.yaml
```

| Item | Meaning |
| --- | --- |
| `env(vars: Env) -> Source` | the environment variables. One that the program is not granted counts as not set |
| `dir(fs: Fs, path = "", optional = false)` | a directory with a file for each setting, named as its variable is. `""` is the directory `fs` is: `settings.dir(root.fs)` with `--grant fs=/etc/orders:ro`, or `settings.dir(root.folder("settings"))` |
| `file(fs: Fs, path, optional = false)` | a file with settings by their fields' keys, and a struct's inside its key; its name ends in `.yaml`, `.yml`, `.toml` or `.json` |
| `values(given: List[(Str, Str)])` | variables that the program gives, for a test: `settings.values([("PORT", "80")])` |
| `s.env(..)`, `s.dir(..)`, `s.file(..)`, `s.values(..)` | the same, added to a `Source`. For each setting the first source that has it counts, in the order written, and then its default |
| `s.read[T](of: shape.Of[T]) -> Result[T, Str]` | the settings, a struct with `@derive(shape)`, or the error with everything that is wrong. With `optional: true` a directory or a file need not be there |

- **Names.** A field's variable is its name in capitals, after the names of the structs around it: `database.host` is `DATABASE_HOST`. `@tag("settings.name=NUM_WORKERS")` gives another (for a struct's field, another start). In a file it is the field's key: its `@key`, or its name.
- **Defaults.** `@tag("settings.default=8080")` is the text to read when no source has the setting. It is checked on every run, used or not. An `Option` without a value is `None`; any other field needs one.
- **Empty.** A variable or a file with nothing in it is not set, as a shell's `NAME=` or a template's hole leave it. The line's end at the end of a file, `\n` or `\r\n`, is not part of the value; nothing else is taken off a `Str`.
- **Types.** As one text: `Str`, `Bytes`, the integers, `Float`, `Bool` (`true` or `false`), refined and distinct types, `secret.Secret`, an enum's variant without a payload, by its `@key` or else its name, in any case and with `-` for `_` (`read-only` for `ReadOnly`; `log.Level` is one), a `List` with commas between (`a, b`) and a `Map` as `a=1, b=2`. A number with a unit is the plain number. A file has these too, lists and maps as its own, and lists of structs. In a file a number may be in quotes, and a `Str` must be a text.
- **Structs.** An `Option` of a struct is there when a source has any of its settings, and then it needs all that a struct does; a default alone does not make one.
- **Files.** A key that is no setting is an error ("c.yaml: `log_level` is no setting, did you mean `logLevel`?"), so a misspelt one is found.
- **Secrets.** What was found for a secret that does not fit is not shown, and the struct prints it as `***`.
- It reads once. For a setting that changes while the program runs, such as a mounted file that Kubernetes writes again, read again.
- A file `settings.lmn` of your own beside the program is the module `settings` there, and not this one: call it `config.lmn`.

`limen deploy` writes the variables of the Deployment from the struct (section 17, A program in Kubernetes).

### mmio

The registers of a microcontroller's devices (section 4, Devices). **Experimental**: it is outside the promise of section 20 and may change in any release. The fields of a `device` have these types: `Reg[T]` for `T`, `ReadReg[T]` for `read T`, `WriteReg[T]` for `write T` and `AddrReg` for `Addr`. An `Interrupt` of a `chip` is a `mmio.Interrupt`.

| Item | Meaning |
| --- | --- |
| `r.read() -> T` | what the register holds; not on a `WriteReg` |
| `r.write(v: T)` | writes the whole register; not on a `ReadReg` |
| `r.update(f: fn(T) -> T)` | reads, and writes what `f` makes of it; only on a `Reg` |
| `r.addr() -> Addr` | the register's address, to give to another device |
| `Addr.offset(n: Int) -> Addr` | the address `n` bytes further |
| `a.write(v: Addr, foreign: Foreign)` | on an `AddrReg`; panics when `foreign` does not allow `mmio` |
| `a.read() -> UInt32` | on an `AddrReg`: the address it holds, as a number |
| `fill(buf: Bytes, run: fn(Addr, Int)) -> Bytes` | has the hardware write into `buf` while `run` runs, and gives `buf` back |
| `drain(buf: Bytes, run: fn(Addr, Int))` | has the hardware read `buf` while `run` runs |
| `i.wait()` | on an `Interrupt` (section 4, Interrupts): waits until it comes |
| `i.handle(run: fn())` | runs `run` in the interrupt each time it comes, until `i.off()` or another `handle` |
| `i.off()` | does not listen to it any more |
| `i.raise()` | has it come |
| `r.feed(values: List[T])` | on a virtual device: what the next reads give, one each; the last one stays |
| `r.writes() -> List[T]` | on a virtual device: every value written, the first one first |

`fill` and `drain` are for DMA, where a device copies memory by itself. `run` is told where the bytes are and how many there are; it starts the transfer and returns once it is over:

```
fn receive(ch: Channel, from: Uart, buf: Bytes, foreign: Foreign) -> Bytes {
    mmio.fill(buf, |at, n| {
        defer ch.control.write(Control.from_bits(0))
        ch.read_addr.write(from.data.addr(), foreign)
        ch.write_addr.write(at, foreign)
        ch.count.write(n.to_uint32())
        ch.control.write(started())
        while ch.control.read().busy {}
    })
}
```

- `receive` is given the bytes and gives them back, and nothing else sees them in between: when another value has the same bytes, the hardware writes into a copy. A buffer that is not shared is not copied.
- The bytes stay where they are until `run` ends, however it ends, so the hardware must be done by then: a driver stops the transfer in a `defer`, which also runs on a panic. The compiler cannot check that a driver does, nor that it wrote the right addresses. That is why the address registers take a `Foreign`: a program that never hands one out has no code that can do this.
- Everything written to memory before the call is there when `run` starts, and what the hardware wrote is there when it has ended.
- `feed` and `writes` on a real device panic.

### supervisor

Tasks that are started again when they fail, as Elixir's and Erlang's supervisors do it: instead of handling every odd failure where it happens, let the broken part end and start it from a clean state.

```
fn main(root: Root) -> Result[(), dyn Error] {
    let clock = root.clock
    let stop = root.signals.stop_requested()
    let jobs: Chan[Str] = channel(100)
    supervisor.run(clock, stop, |e| root.stderr.print(e.line()), supervisor.OneForOne, [
        supervisor.child("watcher", supervisor.Always, |stop| watch(root.net, jobs, stop)),
        supervisor.child("worker", supervisor.Always, |stop| work(jobs, stop)),
    ])?
    Ok(())
}
// watcher started
// worker started
// watcher panicked: index 3 is out of range for a list of length 3 (main.lmn:21:14)
// watcher started again (1)
```

| Item | Meaning |
| --- | --- |
| `run(clock, stop, report, strategy, children, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> Result[(), GaveUp]` | runs `children` until the channel `stop` closes, starting again those that end. `Ok` once all have stopped, or once every child has ended with none to start again; `Err` when it gave up |
| `child(name, restart, run, grace_ms: Int[ms] = 5s) -> Child` | a child that calls `run: fn(Chan[()]) -> Result[(), dyn Error]`, giving it a channel that closes when it should stop |
| `child_after(name, restart, start, run, grace_ms: Int[ms] = 5s) -> Child` | one with something to open first: `run: fn(S, Chan[()]) -> Result[(), dyn Error]` gets what `start: fn() -> Result[S, dyn Error]` gave. The children after it wait for `start`, so they can count on it |
| `nested(name, clock, strategy, children, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> Child` | a supervisor as the child of another, started again when it gives up |
| `Strategy` | what starts again when a child fails: `OneForOne`, that child; `OneForAll`, all of them; `RestForOne`, that child and those after it in the list |
| `Restart` | when a child starts again: `Always`; `OnFailure`, not when it returned `Ok`; `Never`, not even with the others |
| `crew() -> Crew` | children that come and go while their supervisor runs (below), none yet |
| `run_crew(clock, stop, report, crew, max_children: Option[Int] = None, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> Result[(), GaveUp]` | runs the children added to `crew` until `stop` closes, as `run` does a list of them |
| `nested_crew(name, clock, crew, max_children: Option[Int] = None, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> Child` | a crew as the child of a supervisor, started again when it gives up |
| `add(crew, child) -> Result[(), NotAdded]` | starts `child` and waits until it is up. `NotAdded` is `Taken(name)`, `Full(max_children)`, `NotUp(name, why)` or `NotRunning`, and an `Error` |
| `remove(crew, name) -> Bool` | stops a child and waits until it has stopped; `false` when there is none of that name |
| `names(crew) -> List[Str]` | the children it has now, in the order they were added |
| `Event { child, what }` | what `report` gets: the child's name (`db/watcher` for one under the supervisor `db`) and a `What`: `Started(times)`, `Finished`, `Failed(why)`, `Panicked(why, where)`, `Stopped(why)`, `Cancelled`. `e.line()` is it as text for a log, `e.is_failure()` whether something went wrong |
| `GaveUp { last, restarts, within_ms }` | the error of a supervisor that gave up, and the `Event` that made it |

- A child fails when it panics or returns `Err`. One under `Always` that returns `Ok` starts again too, and counts as a restart.
- Children start in the order of the list and stop in the opposite order, one at a time, also when `OneForAll` and `RestForOne` stop some to start them again.
- To stop a child, the supervisor closes its channel and waits. One still running after `grace_ms` is cancelled, as at a group's deadline (section 10). The servers' `serve_until`, `kube.work` and the exporters take such a channel, so they finish what they are doing.
- With more than `max_restarts` restarts in `within_ms`, for all its children together, a supervisor gives up: it stops the children and returns `Err`. Under `nested` that is a failure like any other, for the supervisor above to deal with. In `main`, `?` ends the program with status 1, and Kubernetes or a service manager takes over.
- There is no wait before a restart. A child that depends on something that can be away for a while, such as a database, should try again by itself, with its own backoff, and fail only when that is no use.
- A restart calls the child's function again. Its variables are new; what the function captured is not: a channel keeps the values nobody took, and a `Shared` what was put in it. Make a channel that must not outlive a crash inside the child.
- `run` prints nothing, having no way to. `report` hears of every crash: write it to a log. Supervisors under `nested` call it from tasks of their own, and each waits for it. If it panics, the supervisor stops the children and passes the panic on.
- A task a child starts in a group of its own is not supervised: its panic reaches the child, and the supervisor, only when that group ends (section 15). Give such tasks to `nested`.
- What `catch` cannot stop, a supervisor cannot either: running out of stack or memory, a deadlock and a panic in a callback from C still end the program. A child inside a C call stops only when the call returns.
- In a test, `clock: virtual Clock` (section 12) makes the restarts and the time to stop instant.
- It starts, stops and gives up as Elixir's `Supervisor` does; the tests compare the two. What differs: a child that fails to start the first time is started again like any other, where Elixir's supervisor does not start.

**Children added while it runs.** A list fits the parts of a program. For one task for each customer, connection or tenant, a crew takes children at any time, as Elixir's `DynamicSupervisor` does:

```
let crew = supervisor.crew()
let _ = group g {
    g.go(|| supervisor.run_crew(clock, stop, |e| log.info(e.line()), crew, max_children: Some(500)))
    for shop in shops {
        supervisor.add(crew, supervisor.child(shop, supervisor.Always, |stop| sync(shop, stop)))?
    }
    // later, from any task that has `crew`
    supervisor.remove(crew, "berlin")
}
```

- A `Crew` is shared, not copied, as a channel is: any task can add, remove and list its children, a child of the crew too.
- Each child starts again by itself, as under `OneForOne`, and keeps its place and name. One that ended and does not start again is forgotten, and its name is free. A crew with no children goes on, until `stop` closes.
- A name is there once. `add` answers `Taken` while the crew has a child of that name, also one that is still stopping.
- A child whose `start` fails (`child_after`) when it is added is not kept, tried again or counted as a restart: `add` returns `NotUp`. When that happens in a later start, it is a failure like any other.
- The limit on restarts is for all children together, as for `run`. With many of them, raise `max_restarts`, or a few bad ones end the crew for all.
- The children do not depend on each other, so none waits for another: a slow `start` or a slow stop holds up only who asked for it, and at the end all are told to stop at once.
- A crew that gave up is empty when a supervisor above starts it again (`nested_crew`), as in Elixir: its children were added by someone, who has to add them again.
- Once the crew has stopped or gave up, `add` returns `NotRunning`, `remove` `false` and `names` `[]`. Before it runs for the first time, they wait for it. A crew runs once at a time: a second `run_crew` beside the first panics.
- `report` must not call `add`, `remove` or `names` on its own crew, and a child must not `remove` itself: each would wait for itself. A child that is done returns.

### actor

Actors: tasks that each own a state nobody else can touch, and take messages one at a time. They fit what has a name and a state of its own for a while, such as a chat room, a game, a device or a customer's session.

```
use actor

enum Msg {
    Join(Str),
    Who(fn(List[Str])),      // a question carries the function to answer with
}

fn main(root: Root) {
    let rooms = actor.many(root.clock, "room",
        start: |_id: Int, _| Ok([]),
        step: |mut names: List[Str], m: Msg, _| match m {
            Join(name) => names.push(name),
            Who(reply) => reply(names),
        },
        idle: Some(10min),
    )
    let stop: Chan[()] = channel(0)
    let _ = group g interleaved {
        g.go(|| rooms.run(stop, |e| root.stderr.print(e.line())))
        rooms.tell(42, Join("ana"))
        match rooms.ask(42, Who, 1s) {
            Ok(names) => root.stdout.print("{names}"),      // ["ana"]
            Err(e) => root.stderr.print(e.message()),
        }
        stop.close()
    }
}
```

| Item | Meaning |
| --- | --- |
| `many(clock, name, start, step, idle: Option[Int[ms]] = None, mailbox: Int = 64, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> Many[K, M]` | actors of one kind, one for each key that gets a message. `start: fn(K, Me[M]) -> Result[S, dyn Error]` makes the state for a key and `step: fn(mut S, M, Me[M])` changes it for a message. With `idle`, an actor that got no message for that long ends |
| `one(clock, name, start, step, mailbox: Int = 64, max_restarts: Int = 3, within_ms: Int[ms] = 5s) -> One[M]` | a single actor, which starts with `run`. Its `start` takes only the `Me[M]` |
| `rooms.run(stop, report, grace_ms: Int[ms] = 5s)` | runs the actors until the channel `stop` closes. `report: fn(supervisor.Event)` gets what a supervisor's does, with the actor called `room/42`. The `run` of a `One` returns `Result[(), supervisor.GaveUp]` |
| `rooms.tell(key, m)` | sends `m`, waiting while the mailbox is full |
| `rooms.try_tell(key, m) -> Bool` | sends `m` if there is room for it now |
| `rooms.ask(key, make, within: Int[ms] = 5s) -> Result[R, Lost]` | sends the message that `make: fn(fn(R)) -> M` builds around the function to answer with, and waits for the answer. A variant that holds just that function is such a `make`: `rooms.ask(42, Who)`. Another is written out: `rooms.ask(42, \|reply\| Find("ana", reply))` |
| `rooms.at(key) -> Ref[M]` | the actor for `key`, to keep or hand on, with `tell`, `try_tell` and `ask` without the key. It does not start it. A `One` has those methods too, and its `Ref` is `counter.ref` |
| `rooms.keys() -> List[K]` | the keys of the actors there are now, in order |
| `Lost` | why there is no answer: `TimedOut`, `Crashed(why)`, `NotStarted(why)` with the error of `start`, `Stopped`. It is an error, so `?` passes it on |
| `me.after(wait, m)` | hands `m` to this actor's `step` once `wait` is over; `0ms` is right after this step |
| `me.stop()` | ends this actor after this step |
| `me.at_end(m)` | hands `m` to `step` as the last message before the actor ends, to save its state for instance |
| `me.ref` | this actor's `Ref`, for others to send to |

- **Messages are copied**, as every value is, so sender and actor share nothing. Those of one task to one actor arrive in the order it sent them.
- **An actor does one thing at a time.** While a `step` waits, for a database for instance, its messages wait too, and other actors go on. Work that takes long and must not hold the actor up belongs in a task outside, which tells the actor the result.
- **Starting.** The first message for a key starts its actor, and that message waits for `start`. However many tasks send at once, a key has one actor. When `start` returns `Err`, the questions that wait get `NotStarted`, the other messages are lost, and the next message tries again.
- **Answers** can come later: keep `reply` in the state and call it in another step. Only the first call counts. An actor leaves out a question whose asker has given up, so one that is behind does not work for nobody; use `tell` for what must be done in any case.
- **A panic** in `step` ends the state, not the actor. Who waits for an answer from it gets `Crashed` at once. The actor starts again with what `start` makes, and goes on with the messages that wait: only the one it panicked at is lost. After more than `max_restarts` panics in `within_ms`, an actor of a `many` gives up, as if its `start` had failed; the other actors do not notice. With a `one`, `run` returns `Err(GaveUp)`, also when it is `start` that fails that often, for a supervisor above or `main` to deal with.
- **Ending.** An actor that is idle, or that called `me.stop()`, first gets the message of `me.at_end`, then ends. No message is lost over it: one that arrives meanwhile is taken by this actor or starts the next. An actor with a timer set, or with a question it has not answered, is not idle. After a panic there is no last message, so what must survive one is saved in the `step` that changes it.
- **Stopping.** When `stop` closes, each actor takes the messages that wait for it, gets its `me.at_end`, and ends; timers are forgotten. Those not done after `grace_ms` are cancelled, as at a group's deadline (section 10). After that, `tell` does nothing, `try_tell` is false and `ask` gives `Stopped`, until `run` is called again.
- What is sent before `run` waits for it, so start `run` in a task first: a mailbox that is full makes the sender wait.
- **Waiting in circles.** An actor that asks itself, or two that ask each other, wait until the time is over and get `TimedOut`. Two that `tell` each other while both mailboxes are full wait for ever: use `try_tell` between actors that talk in both directions, or `me.after(0ms, m)` for an actor's message to itself, which needs no room.
- `run` fits a supervisor: `supervisor.child("rooms", supervisor.Always, |stop| { rooms.run(stop, report); Ok(()) })`.
- Each actor is a task, with about 14 KB of memory while it waits: 100,000 take some 1.3 GB, so give those that come and go an `idle`.
- Actors live in one program. With several replicas of a service, each has its own actor for a key.
- In a test, `clock: virtual Clock` (section 12) makes time limits, timers and `idle` instant.

### pubsub

Telling every part of a program that wants to know what happened, as Phoenix's PubSub does for Elixir: a paid order, a line in a chat room, a row that changed. Whoever publishes does not know who listens, nor wait for them. While it is new it is **experimental**: outside the promise of section 20.

```
use pubsub

let orders: pubsub.Topics[Event] = pubsub.topics()

// in any task, for a page or a WebSocket that somebody has open
let sub = orders.subscribe("shop:42")
defer sub.stop()
while let Some(heard) = sub.next() {
    match heard {
        Said(e) => show(e),
        Missed(_) | Cut => reload(),
    }
}

// in any other
orders.publish("shop:42", Paid(7))
```

| Item | Meaning |
| --- | --- |
| `topics() -> Topics[T]` | topics whose messages are `T`s. It is shared, not copied, as a channel is |
| `t.publish(topic, x) -> Int` | tells `x` to all who listen to `topic` now, and gives how many they are in this program. It never waits for a listener |
| `t.subscribe(topic, room: Int = 64) -> Sub[T]` | hears what is published from now on. `room` is how many messages can wait to be taken; less than 1 panics |
| `sub.next() -> Option[Heard[T]]` | waits for the next, and is `None` once the subscription has ended |
| `sub.stop()` | ends it, and forgets what was not taken. One that is not stopped stays, with the messages it has room for |
| `t.close()` | ends every subscription, once it has given what it has. After it `publish` is 0 and a new subscription has ended already |
| `t.link(rand, stop, send, receive, encode, decode, room: Int = 1024) -> Result[(), IoError]` | joins the topics of several copies of the program (below) |
| `Heard[T]` | `Said(T)`, a message; `Missed(Int)`, that many are missing here; `Cut`, some may be missing here, as there was no link to the other copies |

- **A listener that falls behind** misses messages, and the publisher and the other listeners do not notice. It hears `Missed` in the place where they would have been, so what comes after it is newer than the gap: read the state again there and go on.
- **Subscribe first**, then read what the messages are about, from a database for instance. The other way round a change in between is lost.
- **Order.** What one task publishes on a topic arrives in that order. Of two tasks that publish at once, one listener may hear the first before the second and another the other way round.
- **A topic** is any text, and is there while somebody listens to it, so there can be one for each order or room. There are no patterns: who wants to hear of all orders listens to a topic for that, which is published on too.
- Several tasks may wait on one `Sub`: each message goes to one of them. Waiting may be given up, `time.within(clock, 30s, || Ok(sub.next()))`, and taken up again without losing a message.

**Several copies of a program.** With more than one replica, `link` has each hear what the others publish, over anything that gives a text to all of them. It calls `send` to tell them one and `receive` to wait for the next, and runs until `stop` closes. Over Postgres:

```
fn relay(net: Net, rand: Rand, address: Str, orders: pubsub.Topics[Event], stop: Chan[()]) -> Result[(), IoError] {
    let db = postgres.connect(net, rand, address)?
    defer db.close()
    let heard = postgres.listen(net, rand, address, ["orders"])?
    defer heard.close()
    orders.link(rand, stop,
        send: |text| db.notify("orders", text),
        receive: || heard.next().map(|n| Some(n.payload)),
        encode: |e| json.encode(e),
        decode: |text| json.decode(text),
    )
}
```

- `publish` still does not wait, and tells this copy's listeners at once. Its result does not count those of other copies.
- When the connection breaks, `link` returns the error. Run it under a `supervisor`, or in a loop with a pause. At each start everyone here hears `Cut`, since others may have published meanwhile; and the others hear `Cut` when this copy published while it had no link, or more than `room` messages before they could be sent.
- A message that `decode` refuses, from another version of the program during a deploy, is a `Missed(1)`.
- At the stop, what was published before is sent first. A `send` that hangs holds that up: a supervisor's `grace_ms` ends it.
- Postgres takes less than 8000 bytes in a notification, the topic included, and `link` ends with an error at a longer one: send the id of what is large. NATS fits as well, with `nc.publish` and `next` of a subscription.
- Whoever can send on that channel can publish here, so keep it to the program.

### cache

Keeping what takes a while to get, and getting it once however many want it at the same moment, as .NET's HybridCache does: a row that every page shows, an answer of a slow service. When a thousand requests miss the same key, one of them asks the database and the others wait for what it gets. While it is new it is **experimental**: outside the promise of section 20.

```
use cache

let todos: cache.Cache[Int, Todo] = cache.new(root.clock, ttl: 1min)

// in any task
let t = todos.get(id, || find_todo(db, id))?

// after a change
todos.remove(id)?
```

| Item | Meaning |
| --- | --- |
| `new(clock, ttl, max: Int = 10000) -> Cache[K, V]` | an empty cache that keeps a value for `ttl` after it was loaded, and `max` of them at most. It is shared, not copied, as a channel is. `K` is anything a map takes as a key |
| `c.get(key, load) -> Result[V, IoError]` | what is kept, or else what `load: fn() -> Result[V, IoError]` gives, which is then kept |
| `c.peek(key) -> Option[V]` | what is kept in memory, without loading it |
| `c.put(key, v) -> Result[(), IoError]` | keeps `v` in place of what was there |
| `c.remove(key) -> Result[(), IoError]` | forgets a key: call it after a change to what it was loaded from |
| `c.clear()` | forgets all that is in memory |
| `c.len() -> Int` | how many values are in memory, those included that are too old and were not let go yet |
| `c.behind(clock, store, name, ttl, encode, decode, report, wait: Int[ms] = 500ms) -> Cache[K, V]` | the same cache with a store behind it that several copies of the program share (below) |
| `Store` | such a store, for one of your own: `get`, `set` and `remove` of a text by its key. `redis.cache(pool)` is one |

- **When the load fails**, all who waited for it get its error. It is not kept, so the next `get` tries again. To keep that there is nothing, load an `Option`: `cache.Cache[Int, Option[Todo]]`.
- **When the task that loads is cancelled**, because its own request ran out of time for instance, one of those that wait calls its own `load` in its place. One that waits and is cancelled is noticed by nobody.
- **When `load` panics**, the panic goes on in its own task, and those that wait get an error.
- **A change while it is loaded.** What was being loaded when its key was removed may be the old value. It goes to those who wait for it and is not kept, and a `get` after the `remove` does not wait for it.
- **When it is full**, values that are too old go first, and then the one not used for the longest time. A large cache does this in parts of 64 or more, so one that is nearly full may let go of something a little early. `max` counts values, whatever their size.
- A `load` must not `get` its own key, as it would wait for itself.

**Several copies of a program.** Each has its own memory and loads for itself, so with five of them a key is loaded five times at most. With Redis behind it they share what one has loaded:

```
let todos = cache.new(root.clock, ttl: 10s).behind(
    root.clock, redis.cache(pool), "todos", ttl: 10min,
    encode: |t| json.encode(t),
    decode: |s| json.decode(s),
    report: |e| log.warn(e.message()),
)
```

- A value that is not in memory is looked for in the store, and only then loaded; one that was loaded is put there for the second `ttl`. So it can be as old as both together. `name` keeps the caches in one store apart, and has no `:` in it. In Redis the key is `limen:cache:todos:7`.
- `get` goes on without the store when that fails or takes longer than `wait`, and tells `report`. A text that `decode` refuses, from another version of the program, is loaded again.
- `put` and `remove` return the store's error: then it may still have the old value.
- **`remove` reaches the store and this copy's memory.** The others keep what they have in memory until its `ttl` is over, so keep that one short, or tell them with `pubsub`. And a copy that read the old value just before the change may put it in the store just after: then it stays for the store's `ttl` at most.

### ui

Windows on the desktop, made of the platform's own widgets: AppKit on macOS, GTK 4 on Linux. On these two it is under the promise of section 20, which says what of a window may still change. On iOS it is **experimental**, outside the promise, and may change in any release.

```
use ui

struct App { clicks: Int, name: Str }
enum Msg { Clicked, Named(Str) }

fn view(a: App) -> ui.Node[Msg] {
    ui.Column([
        ui.Button("Clicked {a.clicks} times", Clicked),
        ui.Field(a.name, "Your name", |s| Named(s)),
    ])
}

fn step(mut a: App, m: Msg) {
    match m {
        Clicked => { a.clicks = a.clicks + 1 },
        Named(s) => { a.name = s },
    }
}

fn main(root: Root) -> Result[(), IoError] {
    let inbox: Chan[Msg] = channel(8)
    let end = ui.run(root.ui, "Hello", App { clicks: 0, name: "" }, inbox, view, step)?
    root.stdout.print("bye {end.name}")
    Ok(())
}
```

- `ui.soon(ui, title) -> Result[(), IoError]` says that `run` comes. What the platform needs before it can show a window (some 50 ms on macOS) starts then, while the program reads what the window is to show. It is optional, and goes after `ui.code_font` and `ui.palette`; without the grant it gives `Err(Denied)`, and on iOS it does nothing.
- `ui.run(ui, title, first, inbox, view, step) -> Result[S, IoError]` shows a window until the user closes it, and gives the last state. `view(state)` says what the window shows and `step(mut state, msg)` changes the state for each message; both are ordinary functions, pure when written so. After a step the new view is compared with the last one and only what differs changes on screen, so the cursor, the focus and how far a list is scrolled stay. A widget is kept where the new view has one of the same kind in the same place.
- `inbox` brings messages from other tasks: that is how slow work, or a clock, reaches the window. The window's changes wait while `step` runs, so slow work belongs in a task. Closing `inbox` closes the window, and so does cancelling the task that called `run`. Changes are gathered: the window is brought up to date at most 120 times a second, however many messages come.
- The view has the last word on what a widget holds. A `Field` shows its text, so a `step` that ignores a change puts the old text back, and one that stores it in capitals shows capitals. Letters typed while a step runs are not lost: their messages come first.
- `Err(Denied)` without the grant, and `Err(Failed)` where there is no display or a window is open already: a program has one `run` at a time, and at most 32 over its life (section 9, Kept callbacks). That one can show more windows (Windows, below).

| `ui.Node[M]` | Shows |
| --- | --- |
| `Column(nodes)`, `Row(nodes)` | the nodes one above the other, or side by side |
| `Scroll(node)` | the node, scrolling up and down when it is too tall |
| `Group(title, nodes)` | nodes that belong together: a line each on a ground of their own, with a thin line between one and the next, and `title` over it, `""` for none |
| `Label(text)`, `Heading(text)` | text |
| `Note(text)` | text that matters less, small and faint: a count, a status, an explanation |
| `Text(text)` | text in a fixed-width font that scrolls, such as a log: it stays at its end as it grows, unless the user has scrolled up |
| `Button(text, msg)`, `DefaultButton(text, msg)` | a button that sends `msg`; Enter in a field presses the default one |
| `Field(text, hint, fn(Str) -> M)` | one line of text to edit |
| `Check(text, on, fn(Bool) -> M)` | a box to tick |
| `Choice(texts, chosen, fn(Int) -> M)` | one of several, by index |
| `Progress(x)` | a bar, from 0.0 to 1.0 |
| `Rows(texts, chosen, fn(Int) -> M)` | lines to pick one from; `chosen` is an `Option[Int]`. Only the lines in sight have widgets, so there can be many thousands |
| `Listed(places, chosen, fn(Int) -> M)` | the same with a `ui.Place` for each line (Toolbar and sidebar, below): an icon, a title and a small text at the end, or a title with a text under it |
| `ContextMenu(entries, node)` | the node, and the menu the other button brings up over it and what is in it (Menus, below) |
| `RowMenu(fn(Int) -> List[Entry[M]], node)` | around `Rows` or `Listed`, the menu of each line, by its index, asked for as the menu opens; `[]` is none |
| `Swipes(fn(Int) -> List[Swipe[M]], node)` | around those, the buttons beside each line that is drawn aside, by its index (Lines drawn aside, below) |
| `Image(data, text)` | a picture: `data` is a PNG or JPEG file's bytes, from `embed_bytes`, `Fs.read_bytes` or a request. It is as large as it is in pixels, or smaller, in its shape, where there is less room. `text` says what it shows, for screen readers, and stands in its place when `data` is not a picture. Other formats may work on one platform and not on the other |
| `IconButton(icon, text, msg)` | a button that is a small picture; `text` says what it does, for screen readers and under the pointer |
| `Drawing(sketch, text)` | shapes the program draws (Drawing, below); `text` says what they show, for screen readers |
| `Clickable(sketch, text, fn(Float, Float) -> M)` | the same, and a message for each click in it, by where it was |
| `Canvas(board, text, entries, fn(Input) -> M)` | a drawing that fills the room it is given, and hears the keys, the pointer and the wheel (Canvas, below); `text` says what it shows, for screen readers, and `entries` are the menu the other button brings up, `[]` for none |
| `Editor(draft, text, fn(Str, Int, Int) -> M)` | text to write, many lines of it, in a fixed-width font (Editor, below); `text` says what it is, for screen readers |
| `Grow(node)` | the node, taking the space its column or row has left; several share it |
| `Disabled(node)` | the node, shown but not for use |

| `Menus(menus, node)` | the node, and the window's menus: around the whole view only |
| `Toolbar(tools, node)` | the node, and buttons at the top of the window: around the whole view only |
| `Sidebar(places, at, fn(Int) -> M, node)` | the node, and beside it a list of places to go, `at` the one it is at, by index: around the whole view only |
| `Searched(text, hint, fn(Str) -> M, node)` | the node, and a field to search with over the window's sidebar, which must be there; its message has the new text. While something is in it Up and Down go from place to place, and Enter goes to the first, or stays at the one it is at, empties the field and gives the window's editor the keys, as Escape does without going anywhere: around the whole view only |
| `Writing(text, hint, times, fn(Str) -> M, tools, node)` | the node, and some lines to write over the window's sidebar, under a `Searched` field, with buttons under them, as for a message and what is done with it: `Action`, `NoAction` and `More`, the first of them the main one, with its words beside its picture, which stands out once something is written, when Command-Enter presses it (Ctrl+Enter on Linux), Enter begins a line, and Escape gives the window's editor the keys. The lines get the keys each time `times` is another number. It is not shown on iOS yet: around the whole view only |
| `Switched(ways, at, fn(Int) -> M, node)` | the node, and a row of small pictures at the top of the window's sidebar, over a `Searched` field, to go from one list of places to another: `ways` has the picture and the words of each, `(ui.Icon, Str)`, and `at` is the one that is on, a press on which is told too. It is not shown on iOS yet: around the whole view only |
| `Footed(tools, node)` | the node, and buttons at the foot of the window's sidebar, which must be there, under its list, where they stay as it scrolls: `Action`, `NoAction` and `More`, each with its picture and its words, plain until the pointer is over it. Where there is no room for all the first one's words are cut. It is not shown on iOS yet: around the whole view only |
| `Dense(node)` | the node, and the lines of the window's sidebar closer together, for a program whose lists are long, whatever size the platform's settings have for them; on iOS they stay as they are: around the whole view only |
| `Titled(title, under, node)` | the node, and the window's title, with a smaller text beside it, or `""` for none, where the platform has a place for one: around the whole view only |
| `Naming(i, name, fn(Option[Str]) -> M, node)` | the node, with place `i` of the window's sidebar open for the user to write its name where it stands, `name` to begin with; its message has the name when they press Enter or go elsewhere, and `None` when they press Escape. It stays open while the view has it: around the whole view only |
| `Page(draft, text, fn(Str, Int, Int) -> M, fn(Int) -> M)` | an `Editor` whose text looks as it reads (Page, below); the last message is for a press on what leads somewhere, with the byte it starts at |
| `Marks(tools, node)` | the node, and buttons in a small bar beside what is selected in the window's editors, there while something is: around the whole view only |
| `Searching(times, node)` | the node, whose `Searched` field, or the toolbar's `Search`, gets the keys each time `times` is another number: around the whole view only |
| `Offers(places, chosen, given_up, node)` | the node, and those places in a small list at the caret of the window's editors, while there are any: around the whole view only |
| `Given(kinds, given, node)` | the node, and files dropped or pasted in the window's editors, whose endings are all in `kinds`: around the whole view only (What is given, below) |
| `Parts(parts, moved, folded, node)` | the node, and a grip beside each of those parts of the text in the window's editors, to move or fold it: around the whole view only (Parts of a text, below) |
| `Tabs(places, at, pick, close, node)` | the node, and tabs over what the window shows, `at` the one that is seen, by index: around the whole view only (Tabs, below) |
| `Stack(node, screens)` | the node, and the screens gone into from it, a `List[ui.Screen[M]]`, each over the one before (Screens, below): around the whole view only |
| `Away(fn(Bool) -> M, node)` | the node, and the message for the program being put aside, `true`, and coming back, `false` (Screens, below): around the whole view only |
| `Windows(node, windows)` | the node, and other windows beside this one: around the whole view only |

`Node` may gain variants (`..`, section 18).

**How it looks.** The widgets, fonts and colours are the platform's own, light and dark, and follow the user's settings. What lies between them is the same in every program, so a view says what a thing is and not how large or in which colour:

| | macOS, Linux | iOS |
| --- | --- | --- |
| around the page | 20 | 16 |
| between the nodes of a `Column` | 12 | 16 |
| between the nodes of a `Row`, and a title and its `Group` | 8 | 8 |
| a line of a list, at least | 30 | 44 |
| the corners of a `Group`, a list and a `Text` | 10 | 22 |

in points (`src/runtime/limen_ui_look.h`). There are four sizes of text: `Heading` for the page, a `Group`'s title, `Label` for the rest, and `Note` for what matters less. The accent colour is for what is chosen and for the `DefaultButton` alone, of which a page has one. Settings go in a `Group`, a `Row` each with the control at its end; things to pick from in `Listed`; what the page says about itself, such as how many there are, in a `Note` at its foot.

**Menus.** A `ui.Menu[M]` is `Menu(title, entries)`, and an entry is `Item(text, keys, msg)`, `Tick(text, keys, on, msg)` with a tick or room for one, `Off(entry)`, shown but not for use, `Line`, or `Submenu(menu)`; `Menu` and `Entry` may gain variants. `keys` is one letter, digit or sign, pressed with the platform's command key from anywhere in the window: `"S"` is Command-S on macOS and Ctrl+S on Linux. `"shift+S"` and `"alt+S"` ask for those keys too, `"Up"`, `"Down"`, `"Left"` and `"Right"` are the arrows, and `""` is for none. Like the rest of the view the menus follow the state: a line that is chosen sends its message only if the menus of the state at that moment still have it, and for use.

```
ui.Menus([
    ui.Menu("File", [ui.Item("Save", "S", Save)]),
    ui.Menu("View", [ui.Tick("Done items", "", a.done, ShowDone(!a.done))]),
], ui.Column([...]))
```

On macOS every program has the application's own menu (Hide, Quit), Edit (Undo, Redo, Cut, Copy, Paste, Select All) and Window (Close, Minimize), with their usual keys. A menu titled File goes before Edit and the others before Window, and one titled Edit or Window adds its lines to the end of the one there is. On Linux the menus are a bar at the top of the window, with only what the program gives.

`ContextMenu` gives those lines to a widget: the other button brings them up, on macOS also a click with Control, on Linux the menu key and Shift+F10, and on iOS a finger held still. The innermost menu under the pointer is the one that opens, a list's `RowMenu` for the line it is over before any around it. What the user writes in (`Field`, `Editor`, `Page`) keeps the platform's own menu, and a `Canvas` the one it is given. Nothing on the page says that such a menu is there, so its lines should be elsewhere too. It has no keys: those are for `Menus`.

```
ui.RowMenu(|i| [ui.Item("Open", "", Open(i)), ui.Line, ui.Item("Delete", "", Delete(i))],
    ui.Rows(a.names, a.at, |i| Pick(i)))
```

**Lines drawn aside.** On a phone, or with two fingers on a trackpad, a line of a list is drawn aside to show buttons for it. A `ui.Swipe[M]` is `Trailing(icon, text, ink, msg)`, at the line's end, or `Leading(icon, text, ink, msg)`, at its beginning; `Swipe` may gain variants. The button stands on that ink, `Red` for what takes the line away. The first at a side is the one at the edge, and on iOS drawing the line all the way across presses it. On Linux lines are not drawn aside: there the buttons are at the end of the line's menu, those left out that it has by the same words.

```
ui.Swipes(|i| [ui.Trailing(ui.Trash, "Delete", ui.Red, Delete(i))], ui.Rows(a.names, a.at, |i| Pick(i)))
```

The window asks for a line's menu and its buttons as they are needed and waits a moment for them, 0.4 seconds at most: while a `step` or a `view` takes longer than that, none come up.

**Toolbar and sidebar.** A `ui.Tool[M]` is `Action(icon, text, msg)`, `NoAction(icon, text)`, shown but not for use, `Mode(icon, text, on, msg)`, one way of several to see the window, which stands in one group with the `Mode`s beside it and is marked when it is on, or `Toggle(icon, text, on, msg)`, one that is on or off by itself, or `Space`, room between groups, or `More(icon, text, entries)`, a button that opens a menu of those lines, as `Menus` has them, or `Trail(places)`, which says where what the window shows is, in the place of the window's title: the places that lead to it, then that itself; what is before the trail stands at its left and what is after it at the window's end, all of it plain, or `TrailMenu(places, text, entries)`, the same, where the last place opens a menu of those lines, for what is done to it (on Linux a button beside it does, and on iOS there is none), or `Search(text, hint, fn(Str) -> M)`, a field to search with, whose message has the new text: one for a window, the first there is, or `Worded(tool)`, an `Action`, `NoAction`, `Toggle` or `More` with its words beside its picture, such as one that says what is chosen (any other is as it is, but a `Search`, which is not shown; on iOS all are pictures only). iOS puts a `Search` where it has such fields, on an iPhone at the foot of the screen, and in the place of a `Searched` one where there are both. `Tool` may gain variants. A `ui.Place` is `Place(icon, title)`, or `Counted(icon, title, count)` with a small text at the line's end, or `Noted(title, note)`, two lines without an icon, the note under the title, or `Brief(title, aside, end)`, one line without an icon, with a faint text right after the title and a small one at the line's end, which has the ink of an `Inked`, or `Under(steps, place)`, a place so many steps in, as a file in its folder, or `Fold(open, place)`, one that has others under it, with an arrow in the room of the step before it that says whether they are shown (the view gives them only while they are), or `Inked(ink, place)`, one whose icon is in that ink, and in `Faint` its title too, or `Section(title)`, words over the places after it, which is no place to go, but in a `Fold` one to press, that shows those places or not, or `WithMenu(place)`, one that has a menu, whose lines the view's `PlaceMenu(entries, content)` gives by the place's number as the menu opens: the other button brings it up, and nothing in the line says so, so its lines should be elsewhere too, as in `Menus`, or `Adding(place)`, one with such a menu whose first line adds something to the place: on macOS a + at the line's end does that while the pointer is over it, or `Doing(buttons, place)`, one with such a menu and in place of the + a small button for each of its first lines, `buttons` saying the picture and the words of each, `(ui.Icon, Str)`; `Place` may gain variants. `Menus`, `Toolbar`, `Marks`, `Offers`, `Parts`, `Tabs`, `Sidebar`, `Searched`, `Writing`, `Switched`, `Titled`, `Naming` and `PlaceMenu` go around each other in any order, in each window its own. The view has the last word here too: a sidebar shows the place the state is at, not the one clicked. On macOS the user can hide the sidebar and set its width.

**The bar beside a selection.** `Marks` takes the toolbar's tools, for what is done to the words that are selected, as to make them bold. The bar stands over the first line selected, or under the last where there is no room, and the editor keeps the keys and the selection. In it each `Mode` is on or off by itself: the view says which are on, from what the editor's message last said is selected. On iOS its buttons are in the system's own menu over a selection.

**What is offered at the caret.** `Offers` takes places, as a sidebar does, for what may be written where the caret is, as the notes a link can lead to: the view gives them from what the editor's message last said, and none when there is nothing to offer. The list stands under the caret's line, or over it where there is no room, with its first place marked. The editor keeps the keys, and while the list is there Up and Down move the mark, Enter and Tab, or a press on a place, send `chosen(i)`, and Escape sends `given_up`; the list then goes, until the view gives another. It is not shown on iOS yet.

**Parts of a text.** `Parts(parts, moved, folded, content)` takes a list of `ui.part(from, to, folded)`, each from one byte of the text to another, in the order they start; one may be in another, as an item under an item. While the pointer is over a `Page`, the innermost part there has a grip in the margin. Drawn by it to another place, with a line that shows where it would go, it sends `moved(from, to)`: the first byte of the part and of the one it goes before, or `-1` for after them all; never one that is in it. The program changes the text, or not. A press on the grip selects the part. `folded` is `None` for a part that does not fold, and else whether it is folded: beside the grip is then an arrow, always there while it is folded, that sends `folded(from)`; what is not to be seen the program hides with the page's looks. On iOS there are no grips yet.

**Tabs.** `Tabs(places, at, pick, close, content)` has a tab for each place over what the window shows, but not over its sidebar, and none for `[]`. A press on one sends `pick(i)`, and on the button in it, or with the middle button, `close(i)`; as elsewhere the tab that is seen is the one the state is at. The icons are not shown. The keys that go from one to another are the program's, in its menus. It is not shown on iOS yet.

**What is given.** `Given(kinds, given, content)` sends `given(files)` when the user pastes files, or drops them, in an `Editor` or a `Page`, and all of them end as `kinds` says, as in `["png", "jpg"]`. They are `ui.File`s to read, like those of `open_file`, and it takes the same grant, `ui=files`: macOS itself lets the program into a file that comes from the Finder or another program it trusts to say so, and for any other the user is asked in a question that names the file, since a program could put any path on the clipboard itself. The program gets those files alone; up to 8 at a time. The caret is where they were dropped, and the editor's message says so first. A picture that is in no file, as a part of the screen that was copied, comes as one named `picture.png` when `kinds` has `png`, unless there is text with it. Anything else is pasted and dropped as ever. On Linux the user is asked about every file, dropped or pasted, since nothing there says where it comes from. On iOS the message is never sent yet.

A `ui.Icon` is one of the platform's own small pictures, SF Symbols on macOS and the icon theme's on Linux, so the two differ in detail: `Plus`, `Minus`, `Trash`, `Pencil`, `Reload`, `Lens`, `Gear`, `Folder`, `Document`, `Import`, `Export`, `Copies`, `Back`, `Forward`, `Up`, `Down`, `Play`, `Pause`, `Stop`, `Done`, `Cross`, `Circle`, `Star`, `House`, `Person`, `Clock`, `Bell`, `Info`, `Warning`, `Bullets`, `Grid`, `Package`, `Server`, `Terminal`, `Lock`, `Bold`, `Italic`, `Strike`, `Marker` (a highlighter), `Code`, `Link`, `Quote`, `Numbers` (a list with numbers), `Ticks` (one with boxes to tick), `Letters(text)`, a letter or two such as `H1` where no picture says it, `AlignLeft`, `AlignMiddle`, `AlignRight`, `Undo`, `Redo`, `Sum`, `Table`, `Landscape` (a picture), `Percent`, `Money`, `Sheet` (a page with its words), `Book` (an open one), `Web` (dots with lines between them), `Branch` (a line that leaves another) and `Sparkles` (what is made or done by a language model). The icon themes have none for `Sum`, `Percent`, `Money`, `Marker`, `Code`, `Quote`, `Numbers`, `Ticks`, `Web`, `Branch` and `Sparkles`: a button on Linux shows the sign itself. `Icon` may gain variants. `Up` and `Down` are variants of `ui.Input` too, so where nothing says which is meant they are written `ui.Icon.Up` and `ui.Input.Up`.

```
ui.Toolbar([ui.Action(ui.Plus, "New item", New), ui.Space, ui.Action(ui.Trash, "Delete", Delete)],
    ui.Sidebar([
        ui.Counted(ui.Bullets, "All", "{a.items.len()}"),
        ui.Place(ui.Star, "Marked"),
    ], a.at, |i| Go(i), ui.Column([...])))
```

**Drawing.** `ui.sketch(width, height, shapes)` makes a `ui.Sketch`: a drawing so wide and tall in points, for a chart or a diagram. It is as large as that, or smaller, in its shape, where there is less room, and with `Grow` around it larger too: everything in it scales, and a click arrives in the drawing's own measures. The shapes are drawn in order, the later over the earlier, and places count from the top left corner:

| `ui.Shape` | Draws |
| --- | --- |
| `Stroke(points, width, ink)` | a line through the points, a `List[(Float, Float)]` |
| `Fill(points, ink)` | what such a line has inside |
| `Box(x, y, width, height, ink)` | a filled box, from its top left corner |
| `Disc(x, y, radius, ink)`, `Ring(x, y, radius, width, ink)` | a filled circle, or its line, from its middle |
| `Words(x, y, text, size, side, ink)` | a line of text in the platform's font, `size` points tall, with `y` at its middle; `side` is `Beside`, starting at `x`, `Around` it or `Before` it |
| `Lettered(x, y, text, size, bold, italic, side, ink)` | the same, in bold, italic or both |
| `Coded(x, y, text, size, bold, italic, side, ink)` | the same in the platform's fixed-width font, as code is written |
| `Within(x, y, width, height, shapes)` | the shapes, seen only inside that box; one may hold another |
| `Placed(x, y, picture)` | a `ui.Picture`, made by `ui.picture(width, height, shapes)`, with its top left corner there; what goes past its edges is not seen |
| `Shot(x, y, width, height, photo)` | a `ui.Photo` that fills that box (Photos, below) |

A `ui.Ink` is a colour: `Plain`, the text's, `Faint`, for what matters less, `Accent`, that of what is chosen, `Red`, `Orange`, `Yellow`, `Green`, `Blue`, `Purple`, `Grey`, `Pink`, `Teal` and `Paper`, the ground that text to edit stands on, which are the platform's and follow its light and dark style, `Rgb(r, g, b)`, 0 to 255 each, or `Sheer(ink, x)`, the ink seen through, from 0.0 to 1.0. `Sketch`, `Shape` and `Ink` may gain fields and variants. The keyboard does not reach a `Clickable`: give what it does another way too, such as a menu.

```
ui.Grow(ui.Drawing(ui.sketch(200.0, 100.0, [
    ui.Stroke([(0.0, 90.0), (200.0, 90.0)], 1.0, ui.Faint),
    ui.Box(20.0, 40.0, 30.0, 50.0, ui.Blue),
    ui.Words(35.0, 30.0, "42", 12.0, ui.Around, ui.Plain),
]), "a bar at 42"))
```

A `ui.Picture` is shapes made ready once. A program that shows the same ones again, somewhere else or not, keeps the picture in its state and places it: a table that scrolls makes a picture of each few rows and only moves them. On macOS a canvas with pictures in it draws each one once, as long as it stays in sight, and moves it after that.

`examples/chart_app.lmn` draws a chart whose bars can be clicked.

**Canvas.** For what no widget is, such as a grid of cells: the program draws all there is to see and hears all the user does. `ui.board(shapes)` makes a `ui.Board`, whose places are in points from the canvas's top left corner and do not scale. The canvas takes the room its column, row or window has left, without a `Grow` around it; alone in a window it fills it to the edges, where other content stands a little in from them. The shapes can change with every step of the wheel: only the canvas is drawn again.

| `ui.Input` | Heard when |
| --- | --- |
| `Sized(width, height)` | at first, and whenever its size changes |
| `Down(x, y, times, held)` | the button goes down: `times` is 1, or 2 for the second click of a double one |
| `Moved(x, y)` | the pointer moves with the button down, outside the canvas too. While it is held still outside, this comes again about every 40 milliseconds, so that a program can scroll |
| `Up(x, y)` | the button goes up |
| `Aside(x, y)` | the other button goes down, or on macOS the button with Control, or on iOS a finger is held still. The menu shows after the program has taken this in, with the entries of the view that comes of it |
| `Wheel(dx, dy)` | the wheel or the trackpad turns: how many points further right and down to look, in the direction the user has set |
| `WheelAt(x, y)` | just before a `Wheel`, when the pointer, or the finger, is at another place than it was for the last one: where the wheel turns, for a canvas with several parts that scroll |
| `Hovered(x, y)`, `Unhovered` | the pointer moves over the drawing with no button down, and it is no longer over it, but outside or on one of the board's `controls`: only for a board that `hovers` |
| `Pressed(key, held)` | a key is pressed: its name, one of `"Left"`, `"Right"`, `"Up"`, `"Down"`, `"Enter"`, `"Tab"`, `"Escape"`, `"Backspace"`, `"Delete"`, `"Home"`, `"End"`, `"PageUp"`, `"PageDown"` and `"F1"` to `"F12"`, or the text it types. Shift and Tab are `"Tab"` with `shift`. A canvas hears the keys `"F1"` to `"F12"` while the sidebar has the keyboard too |
| `Edited(text, from, to)` | the user changed the field's text, or what is selected in it |
| `Clicked(id)`, `Closed(id)` | one of the board's `controls` was pressed, or a tab of them is to close |
| `Listened` | a screen reader looks at the canvas for the first time: from now on what the board has as `spoken` is of use |
| `Reached(id)`, `Sought(id)` | the reader pressed one of the board's `spoken`, or went to one, which should come into view |
| `Dark(yes)` | the platform's style is the dark one: before the first `Sized` when it is, and whenever it changes. The `Ink`s follow it by themselves; this is for a drawing in `Rgb` that has a dark kind |

`held` is a `ui.Held`, whose `shift`, `alt` and `command` say which of these keys are down; `command` is Command on macOS and Ctrl on Linux, and `ui.held(shift, alt, command)` makes one for a test. `Board`, `Edit`, `Control`, `Style`, `Input` and `Held` may gain fields and variants. A program that falls behind is not buried: the `Moved` that come meanwhile are one, the last, the `Wheel` are one, their sum, and so for `Sized` and `Hovered`. A letter with Command or Ctrl that no menu has is not heard. The text an input method or a dead key makes comes as one `Pressed` when it is done.

A board's `edit` is an `Option[ui.Edit]`: a text field of the platform's over the drawing, without a border, on `Paper`, its text 13 points tall and beginning 2 points from its left. `ui.edit(x, y, width, height, text, from, to)` makes one, with `from` and `to` what is selected, in bytes of the text, the caret at `to`; `bold`, `italic`, `coded` (in the fixed-width font, as `Coded` has it) and `takes` are for `with`. `takes` are the keys that go to the program, as `Pressed`, and not to the field, but not while an input method is at work in it:

```
{ ui.board(shapes) with edit: Some({ ui.edit(40.0, 22.0, 96.0, 21.0, a.text, a.from, a.to) with takes: ["Enter", "Tab", "Escape"] }) }
```

With `bezel: true` the field is one as elsewhere in the platform's windows, with its edge, and its ring while it has the keyboard; `hint` is what stands there while there is no text.

A board's `controls` are buttons and tabs of the platform's over the drawing, where a drawn one would not look or feel like them. `ui.control(id, style, x, y, width, height, text)` makes one; `icon`, `both` (the text beside the icon; else it is what the button does, in words), `on` and `off` are for `with`:

```
{ ui.board(shapes) with controls: [
    ui.control(1, ui.Main, 40.0, 60.0, 120.0, 28.0, "Open Folder…"),
    { ui.control(2, ui.Quiet, 170.0, 62.0, 24.0, 24.0, "New Terminal") with icon: Some(ui.Plus) },
    { ui.control(3, ui.Tab, 40.0, 8.0, 160.0, 27.0, "notes.md") with on: true },
] }
```

`ui.Push` is a button and `ui.Main` the one that stands out; `ui.Quiet` has no edge until the pointer is over it, as in a bar; `ui.Tab` looks as those of `Tabs` do, with what closes it, and one without a text, whose title the program draws, has its name for screen readers as its `hint`; `ui.Unfocused` is a field without the keyboard, with a `hint` too, for a program that answers a press on it with an `edit` in its place. A button with `glass: true` floats over what is drawn, which moves under it: from macOS 26 on it is of glass, and elsewhere it has a ground that the letters under it do not show through. The `id` is the program's, one for each on the board: a control stays the same one from view to view while its id does. A press is `Clicked(id)` and leaves the keyboard where it is; the second press of a double one is not for a control that has only come there since the first. The canvas hears no `Down` for a press on a control, and the controls are over all that is drawn, so a view that draws something in front leaves out those it covers.

A board with `hovers: true` hears where the pointer is with no button down too, for a drawing in which something shows under it. Each `Hovered` is a step of the program and a view, so a board says it only where something comes of it. While a button is down there is `Moved` instead. What is drawn can move under a still pointer, as when it scrolls: the program knows the last place. A finger does not hover, and iOS says neither.

A board with `taken_by: Some((width, height))` goes up to the window's top on macOS, under the buttons that close the window and in the place of its title: for a program that draws a bar of its own there. The canvas must be alone in its window, without a toolbar or a sidebar. The window is taken by the box so wide and tall in the canvas's top left corner, where the canvas hears no press but its `controls` can be pressed; the window's buttons are in the first 78 by 28 points of it. Whether a board has one is asked as its window first shows it, and it changes nothing elsewhere.

A board's `spoken` is what a screen reader finds on the drawing, which is nothing by itself, in the order that it is read in. `ui.spoken(id, what, x, y, width, height, text)` makes one, where `what` is `ui.Prose`, `ui.Titling`, `ui.Linking`, `ui.Pushing`, `ui.Ticking(on)`, `ui.Filling(text)` or `ui.Picturing`: text, the title of what follows, a link, a button, a box that is ticked or not, a field with what is in it, and a picture with what can be seen in it. A part stays the same one from view to view while its id does, so that the reader keeps its place; one that lies beside what the canvas shows can be given too. The `controls` and the `edit` are read out without it. It works on macOS; elsewhere it changes nothing, and no `Listened` comes.

The canvas has the keyboard when its window opens, when it is pressed, and when its field goes, unless the user has gone to another widget meanwhile; while the field is there the keyboard is the field's, also after a press beside it. The view has the last word on what the field holds, as for a `Field`, so `step` keeps all three of what `Edited` brings: one that keeps the text alone puts the caret back each time. A key typed after the one that brought the field, before it is on screen, still comes as `Pressed`: add it to the text.

Cut, copy, paste, undo, redo and select all (`"X"`, `"C"`, `"V"`, `"Z"`, `"shift+Z"`, `"A"`) are the text's own while the user is in a `Field` or a canvas's field, though the program's menus have lines with those keys, and the program's lines at any other time. On macOS the line of the Edit menu whose key the program takes gives way to the program's, which then does the text's work while the user is in one. In a canvas's own menu the keys only show.

On iOS a finger is not a pointer. A tap is `Down` and `Up`, both once it is known to be one, and a finger drawn along is the `Wheel`, which goes on for a while after a flick. Where the program has something to take hold of, as the corner of what is selected, it says so with the board's `grips`, a list of `(x, y, width, height)`: a finger that starts in one is the pointer, from `Down` at once to `Up`, and scrolls nothing. Since it cannot go further than the screen, a `Moved` within 24 points of the canvas's edge comes again too while the finger is still. A mouse or a trackpad on an iPad is a pointer as elsewhere, and a keyboard's keys are heard as elsewhere.

The phone's keyboard is out while the board has an `edit`, and stays when the next view has one elsewhere; the canvas is then as much smaller, which `Sized` says. Its Return is `"Enter"`. For the keys it does not have, `strip` in an `Edit` puts buttons over it: one that `takes` has too comes as `Pressed`, with an arrow or a sign for the keys named above and else by its name, and any other is a text that it types. macOS and Linux do nothing with `grips` and `strip`.

```
{ ui.edit(40.0, 22.0, 96.0, 21.0, a.text, a.from, a.to) with takes: ["Enter", "Tab", "Done"], strip: ["Done", "Tab", "=", "("] }
```

`examples/grid_app.lmn` is a grid that scrolls, selects and edits. On Linux Canvas does all of the above but for this: an input method's unfinished text is not seen, and its choices are not placed, until the field is there; and the field is no smaller than GTK's least size for one. On macOS what is selected is always given with `from` before `to`, whichever way it was made.

**Editor.** `ui.draft(key, text, from, to)` makes the `ui.Draft` an `Editor` shows: its text, and what is selected in it, in bytes, `from` and `to` the same for a caret. The message has the same three after each change of the text or of what is selected, `from` before `to`. The view has the last word on all three, as for a `Field`, so `step` keeps them all. What `step` changes in the text goes in where it differs: the rest stays where it is on screen, and the user can undo it as what they typed.

`key` says which text it is, such as a file's name. With another key the editor starts afresh, with the new text, at what is selected in it, and with nothing to undo; what the user did to the last text and the program had not heard of yet is dropped, so it never lands in the new one.

```
struct Note { file: Str, text: Str, from: Int, to: Int }

ui.Grow(ui.Editor(ui.draft(n.file, n.text, n.from, n.to), "The note", |s, from, to| Wrote(s, from, to)))
```

A window with an editor in it, however its columns and rows stand, has the view to its edges, as one with a canvas alone or above other things does, and opens as large. What stands over or under it in a `Column`, as a line that says what was done, keeps off the edges.

It writes what is typed, with no curly quotes or corrections, and has the platform's spelling marks on macOS. Cut, copy, paste, undo, redo and select all are its own, as in a `Field`. A `Draft`'s `inks` are the parts of its text in another colour than the rest, each `(from, to, ink)` in bytes, one after the other: `{ ui.draft(key, text, from, to) with inks: found }`. `Draft` may gain fields.

**Page.** `Page` is an `Editor` for text with signs in it, such as Markdown, that is written on the formatted page: the text stays what it is, and the draft says how each part looks. The program reads the text, in `view` or before it, and gives:

- `looks`, a list of `ui.Look`, for parts of the text, one after the other. `ui.look(from, to, ink)` is a part, in bytes, in another colour, and its fields are what else differs: `size`, how many times the page's own, `bold`, `italic`, `struck`, `ground`, the ink under it, `leads`, whether a press on it is a message, and `shown`, a `ui.Guise`: `Itself`, `Nothing`, for signs that are not to be seen, or `Instead(picture, drop)`, a `Picture` in its place that goes `drop` under the line the letters stand on. What is not seen is in the text all the same: the caret goes through it, and it is copied with the rest. Looks that lead and touch are one to press.
- `blocks`, a list of `ui.Block`, for whole lines. `ui.block(from, to)` goes from where a line starts to where one ends, and its fields are the room `before` the first line and `after` the last, how far the lines are `inset`, how much less (`hang`) the first line of each paragraph is, the `ground` under them all, and the ink of a line along their `side`.
- `size`, how large the letters are, and `measure`, how wide the lines are at most; they are then in the middle. 0.0, as `ui.draft` has them, is what the platform has, and all the room.
- `hint`, what stands in it, faint, while there is no text, as in a `Field`. An `Editor` has it too. It does not show on iOS yet.

```
let title = { ui.look(2, 7, ui.Plain) with size: 1.6, bold: true }
let sign = { ui.look(0, 2, ui.Faint) with shown: ui.Nothing }
ui.Page({ ui.draft("a", "# Title", at, at) with looks: [sign, title] }, "The note", |s, from, to| Wrote(s, from, to), |at| Pressed(at))
```

Looks that depend on where the caret is, as signs that show while it is in them, are the program's to give: the message says where it is. Looks that overlap or are out of order are left out. On iOS only the colours show so far. `Look`, `Block` and `Guise` may gain fields and variants.

**Files.** Under `--grant ui=files` a program can ask its user for a file, and gets that file and nothing else of the disk, whatever `Fs` it was granted: picking the file is what grants it.

| Item | Meaning |
| --- | --- |
| `open_file(ui, title, kinds) -> Result[Option[File], IoError]` | the platform's dialog to pick a file to read; `None` when the user picks none. `kinds` are the endings to show, as in `["txt", "md"]`, or `[]` for every file |
| `edit_file(ui, title, kinds)` | the same, for a file to write too |
| `save_file(ui, title, name)` | the dialog to save under a name, `name` suggested. A new file is there afterwards, empty; one that exists keeps what it holds until `write` |
| `f.name()` | the file's name, without its folder |
| `f.read()`, `f.read_bytes()` | all of it: `Result[Str, IoError]`, `Result[Bytes, IoError]` |
| `f.write(text)`, `f.write_bytes(bytes)` | `Result[(), IoError]`: puts that in the place of what it held. It is written where it is, so a program that stops halfway leaves part of both |
| `f.close()` | gives it back; using it is an error from then on |

| `open_folder(ui, title, kinds) -> Result[Option[Folder], IoError]` | the dialog to pick a folder: `folder.fs` is an `Fs` of all that is in it, for reading and writing, and `folder.path` says where it is. With `kinds`, as for `open_file`, the user can also pick such a file, which gives the folder it is in, and `folder.file` its name |

**Folders again.** `--grant ui=recent` is `ui=files` and more: a folder the user picks is the program's in later runs too. `ui.recent_folders(ui) -> Result[List[Str], IoError]` says where the last ten are, the last one first, and `ui.open_recent(ui, path) -> Result[Folder, IoError]` opens one without a dialog; `ui.forget_recent(ui)` forgets them all, as for a menu's "Clear Menu". The helper keeps them, in the user's `Application Support/Limen/recent` on macOS and `$XDG_STATE_HOME/limen/recent` on Linux, for the program that is at that place on the disk, so another one or a copy elsewhere has its own. A path that is not among them is `Err(Failed)`, as is a folder that is gone or has become a link, which is then forgotten. A program that `fs` lets write to that place could add to them, as it could be given the folder. iOS keeps none.

`print(ui, title, pdf) -> Result[Bool, IoError]` prints the pages of a PDF with the platform's dialog, under the same grant, and says whether the user did. Each page is made as large as the paper allows. The platform reads the PDF outside the program's sandbox, so print what the program made itself, as with the `pdf` package, and not what came from somebody else. On Linux it takes GTK 4.14.

A picked folder is the program's until it ends, also while its sandbox is on: the helper that shows the dialog, which is outside, hands over the leave for that folder, and the program can give itself none. `ui.folder(path)`, a method of `Ui`, is the `Fs` of a folder that was picked before, and refuses everything for any other path. It does not go together with an `exec` grant, as `folder` grants do not.

The platforms' dialogs differ: with `kinds` macOS's takes a folder or such a file, Linux's only the file, and iOS's only a folder. Linux's sandbox takes no more folders once a program runs, so there the helper does the work: what the program does through that `Fs` it asks of the helper, which does it for the folders its user picked and for nothing else, and hands over the files it opened. Reading and writing them then goes as ever. A folder's `full_path` is of no use to C code there, `sql.open` among it, which would open the file itself.

The task that asks waits until the user is done, so it is not `step` that asks but a task, which sends the window a message with the outcome (`examples/todo_app.lmn` does). Dialogs show one at a time, a second one waiting for the first; cancelling the task leaves its dialog up, and what is picked in it is dropped. The dialogs work without a window too, in a program that only asks for files. `Err(Denied)` without the grant, `Err(Failed)` where there is no display or the file cannot be opened.

```
fn add_from(desk: Ui, inbox: Chan[Msg]) -> Result[(), IoError] {
    if let Some(f) = ui.open_file(desk, "Add the items of a list", ["txt", "md"])? {
        defer f.close()
        inbox.send(Added(f.read()?))
    }
    Ok(())
}
```

**Photos.** `ui.photo(ui, data) -> Result[Photo, IoError]` reads a picture file, given as its bytes, and keeps it for the program's drawings: a `Shot` shows it, and a view that is made anew for each key holds only its number. `photo.width` and `photo.height` are its size in points, as the file says or else one to a pixel. PNG and JPEG work everywhere; macOS and iOS also read what the system does, as HEIC, WebP, GIF (its first picture) and TIFF. Reading a large one takes a while, so it belongs in a task, which sends the window a message. It needs `--grant ui=window`, and bytes that are no picture are `Err(Failed)`. `ui.forget_photo(photo)` gives its room back: a drawing that still has it shows nothing there. `ui.no_photo(width, height)` is one for tests, which shows nothing.

**Film and sound.** This part is **experimental**: it is outside the promise of section 20 and may change in any release. The system decodes and plays; which pieces, and when each is shown, is the program's to say, so it can play a film from any file it can read or as it comes over the network. All of it needs `--grant ui=window` (`Err(Denied)` without it). Here macOS and iOS have it; on Linux making a speaker or a decoder is `Err(Failed)` for now.

- `ui.film_decoder(ui, codec, setup, width, height) -> Result[FilmDecoder, IoError]` is for one film: `codec` as web pages name it (`"avc1.64001f"`, `"hvc1.1"`, `"vp09.00.10"`, `"av01"`) and `setup` what an MP4 file has in its `avcC`, `hvcC`, `vpcC` or `av1C`. `d.picture_of(piece) -> Result[Option[Photo], IoError]` decodes the next piece, in the order of the file; its picture may be due after that of a later piece, which the file says.
- `ui.film(ui, width, height) -> Result[Photo, IoError]` is a photo whose picture changes: a `Shot` shows it, and `ui.show(film, picture)` gives it another, which the window shows at once without a new view. The picture's own photo has nothing any more; one that is not shown is given back with `ui.forget_photo`, as is the film at its end.
- `ui.sound_decoder(ui, codec, setup, rate, channels) -> Result[SoundDecoder, IoError]` is the same for sound: `"mp4a.40.2"` (AAC, with its AudioSpecificConfig), `"mp3"`, `"opus"` and `"flac"`. `d.sound_of(piece) -> Result[Bytes, IoError]` gives it as a speaker takes it, at `d.rate` and with `d.channels`, two at most. `d.reset()` comes before a piece from elsewhere in the sound.
- `ui.speaker(ui, rate, channels) -> Result[Speaker, IoError]` plays numbers of 16 bits, little-endian, one for each channel in turn. `s.play(sound) -> Bool` takes half a second ahead and waits for room, so it belongs in a task; it is `false` once the speaker is closed. `s.heard()` is how many seconds of it have been heard, which is the clock for a film's pictures. `s.hold(yes)` stops it and has it go on, `s.loud(0.5)` is how loud, and `s.hush()` forgets what was not heard and counts from 0.0 again.

Decoders and speakers have a `close()`.

**Colours.** `ui.palette(ui, own) -> Result[(), IoError]`, called before `run`, gives inks colours of the program's own: each of `own` is an ink, its `Rgb` in light windows and its `Rgb` in dark ones, as in `(ui.Accent, ui.Rgb(0, 159, 255), ui.Rgb(0, 159, 255))`. They are used wherever the ink is; on macOS and iOS also `Plain` for an editor's text, and on macOS `Paper` for the ground of the window and of an `Editor`, with the sidebar and what is over the text a little off it, and `Accent` for the caret and the place the sidebar is at. An ink that is left out stays the platform's. It needs `--grant ui=window`, and an ink that is an `Rgb` itself, or a colour that is none, is `Err(Failed)`.

**Fonts.** `ui.code_font(ui, files) -> Result[(), IoError]`, called before `run`, has the program's own font stand where the platform's fixed-width one would: in `Coded`, `Editor` and `Text`. Each of `files` is the bytes of a TrueType or OpenType font, as `embed_bytes` gives them; which face it is, bold, italic, both or neither, is read from the font, and a face that no file has stays the platform's, as does a letter the font lacks. It needs `--grant ui=window` (`Err(Denied)` without it), gives `Err(Failed)` for bytes that are no font, and installs nothing: the font is the program's alone.

**Clipboard.** Under `--grant ui=clipboard`, `ui.copy(ui, text) -> Result[(), IoError]` puts text on the clipboard and `ui.paste(ui) -> Result[Option[Str], IoError]` gives the text there, whichever program it is from, or `None` when there is none. The user's own copying and pasting in a `Field` needs no grant: the text goes where the user puts it. Both take an open window (`Err(Failed)` without one, `Err(Denied)` without the grant). On Linux a window sees the clipboard while the user is in it, and what a program copied goes when it ends, unless the desktop keeps it. macOS may ask the user before a program pastes, and `paste` waits for the answer, so it belongs in a task and not in `step`.

**Windows.** A `ui.Window[M]` is `Window(key, title, close, content)`, which may gain variants, and is there while the view has it: a `step` opens a window by changing the state, and the view shows it for that state. `key` says which window it is from one view to the next (a key given twice counts once), so its title and content can change while it stays. Its close button sends `close`, and the window goes when the view leaves it out; until then it stays. Closing the first window ends `run`, and the others go with it. A window's `content` can have `Menus` of its own. macOS has one menu bar, with the menus of the window in front, or the first window's when that one has none.

```
ui.Windows(list_of(a), a.open.map(|id| ui.Window(id, a.items[id].name, Closed(id), details(a.items[id]))))
```

**Screens.** A `ui.Screen[M]` is `Screen(key, title, back, content)`, which may gain variants: what the user goes into from a list, as a note or a message, and is there while the view has it, as a window is. `Stack` has them in order, and the last is in sight. On an iPhone or iPad a screen slides in over the one before it, with a button to go back, and a finger drawn from the edge goes back too. On macOS and Linux the last screen stands in the window's place, with its title and a `Back` button first in its toolbar. Going back sends `back`, and the screen goes when the view leaves it out; one that the view keeps comes back in sight. A screen's `content` can have a `Toolbar` of its own; the menus and the sidebar are the window's. A `Window` can have a `Stack` too.

```
ui.Stack(list_of(a), a.open.map(|id| ui.Screen(id, a.items[id].name, Back, details(a.items[id]))))
```

iOS puts a program aside when its user goes to another, and may end it later without a word, so what is to be kept is saved then: `Away` around the view says when, and the program has some seconds for it. macOS and Linux never send its message, since a window there runs on behind the others.

**Tests.** `ui.start(first, view, step)` runs the same three without a window, a display or a grant. `t.click(text)`, `t.enter(hint, text)` and `t.choose(text)` do what a user would to the first widget that matches and can be used, and give `false` when there is none; `click` presses the toolbar's buttons too and `choose` goes to the sidebar's places, `enter` works its search field and the toolbar's, `t.name(Some(text))` or `t.name(None)` ends the `Naming`, and `t.take(Some(text))` or `t.take(None)` what is offered at the caret; `t.give(files)`, each a name and its bytes, drops them in the editor; `t.click_at(text, x, y)` clicks in the `Clickable` with those words, and `t.hear(text, input)` gives the `Canvas` with those words an `Input`; `t.write(text, s, from, to)` leaves the `Editor` or `Page` with those words holding `s`, and `t.press(text, at)` presses what leads somewhere at that byte of the `Page`; `t.drag(from, to)` moves the part of `Parts` that starts at byte `from` before the one at `to`, or after them all with `-1`, and `t.fold(at)` presses its arrow; `t.tab(text)` and `t.close_tab(text)` press a tab and its button; `t.menu(text)` chooses a line of the menus, of a canvas's own, of a `ContextMenu` or of a `More`, `t.menu_at(row, text)` one of the menu of a line of a list or of the sidebar, and `t.swipe(row, text)` presses a button beside a line that is drawn aside; `t.close_window(title)` presses the close button of a window beside the first; of a `Stack` only the last screen is there, and `t.click("Back")` goes back from it; `t.put_aside(aside)` sends the message of `Away`; all of them look at every window, the first one first; `t.tell(msg)` is a message from a task, `t.shows(text)` whether some widget shows exactly that, and `t.state` the state.

```
test "clicking" {
    let mut t = ui.start(App { clicks: 0, name: "" }, view, step)
    assert(t.click("Clicked 0 times"))
    assert(t.shows("Clicked 1 times"))
}
```

**Platforms.** The window lives on the process's first thread, as both toolkits require, and Limen's tasks on the others. Only a program that uses the module is linked with a toolkit. `limen build --target` refuses one, since the other platform's toolkit is not here to link. On macOS that needs the command line tools Limen already needs; on Linux the GTK 4 development files to build (`libgtk-4-dev`) and the library to run, and a Wayland session: X11 is not supported inside the sandbox. Screen readers read and work the window on both: on Linux over the desktop's accessibility bus, through a process of the program's own outside the sandbox (section 9), and without one where the desktop has none or `GTK_A11Y=none` is set. Windows follow the desktop's light or dark style as it changes, and on Linux its font, text size and icons too, which another such process tells the program from the desktop's settings; fonts installed for one user, in their home directory, are out of the sandbox's reach.

## 20. Stability and editions

Limen 1.0 comes with one promise: **a program that builds with 1.0 builds with every 1.x release, and does the same thing.** "Builds" means that `limen check`, `build`, `run` and `test` accept it, with the same limen.toml and limen.lock. "The same thing" means what this document says the program does. Where this document says something is unspecified, it stays unspecified. The rest of this section says what the promise covers, its few exceptions, and how the language changes anyway: through deprecations, editions, and a 2.0 that is not planned.

### Versions

Releases are numbered `MAJOR.MINOR.PATCH`. A minor release (1.3) may add to the language, the standard library and the tools, and may deprecate. A patch release (1.3.1) only fixes bugs, under the same promise. Only 2.0 may break what the promise covers, and there are no plans for one: the language changes through editions instead (below).

Only the latest minor release gets patch releases, security fixes included. A fix is never backported to an older minor, since moving to the latest one breaks nothing.

### What the promise covers

- **The language.** Its syntax, its types and what a program means, as sections 2 to 16 describe them.
- **The standard library.** Every `pub` item of every module in section 19, the prelude, and the built-in methods of section 11, with the signatures and behavior written there. A `pub` type of the standard library changes only as the table in section 18 ("Types that may grow") allows: a struct or enum written with `..` may gain fields or variants, and no other may.
- **Capabilities.** A program never needs a grant it did not need before to keep doing what it did, and a capability never comes to allow more than it did: `only`, `under` and the `caps` of limen.toml keep their meaning.
- **limen.toml and limen.lock.** Every table, key and lock line that 1.0 reads keeps its meaning, and a lock written by one 1.x release is read by every later one.
- **Diagnostic codes.** A code keeps its meaning, and is never reused for another. A code may stop being reported, because the check moved to another code or the case became legal; `limen explain` still knows it, and says so ("No longer reported", like W0004).
- **The commands.** The commands and flags of section 17, their exit statuses, and the fields that the `--json` outputs (`check`, `caps`, `lint`, `test`) document.
- **Calling C.** Which Limen types cross to C and how (section 9), so that a foreign block that works keeps working.

### What it does not cover

- The wording of diagnostics, notes and fixes, and the order diagnostics come in. Tools read the code and the span, which are stable.
- New warnings and lints. A later release may report more W and L codes. A warning never stops a build, so this breaks no one; a project that turns warnings into failures in its own CI has chosen to be told.
- New fields in a JSON output, new keys a later release accepts in limen.toml, new commands and flags, and new tools in `limen mcp`. A reader of the JSON ignores a field it does not know.
- The C the compiler writes, its names and layout, the flags it gives the C compiler, and the runtime's own C functions. Only foreign blocks (section 9) are an interface to C.
- Performance: speed, memory use, binary size and build time. A release may be faster or slower, though a slower one is treated as a bug.
- The environment variables that tune the runtime, such as `LIMEN_THREADS`, `LIMEN_BLOCKING_THREADS`, `LIMEN_STACK_KB`, `LIMEN_URING` and `LIMEN_LEAKCHECK`. A release may ignore one or give it another default; a program behaves the same without them.
- `limen eval`, `limen repl` and the playground, which run a subset of the language and may change what they refuse, and what the REPL prints.
- Which platforms releases are built for (section 21).
- What is marked experimental: the `ui` module on iOS and `--target ios-simulator`, film and sound in `ui`, and what is new there: `Dark`, `hovers`, `spoken` and `print`; the `quic` module; and, while they are new, the `nats`, `kafka`, `pubsub` and `cache` modules (section 19).
- How a window of the `ui` module looks: the platform's widgets, their sizes, spaces, colours and pictures, and what a newer macOS or GTK makes of them. What a view shows, the messages it sends and when, and what each grant lets the program do are covered. Where section 19 says that a platform lacks something, a release may add it.
- `limen build --quick` (section 17), experimental too: which programs it takes, and whether the flag stays.
- Microcontrollers, which have run in emulators and not on a real board: `device`, `chip`, `Addr` and `root.chip` (section 4, Devices), the `mmio` module (section 19), and in sections 17 and 18 the `--target` names of chips, boards and QEMU, `[board.NAME]`, `limen flash` and `limen gen` from an SVD file.
- Programs that are a virtual machine's kernel (section 17, Virtual machines): the `--target` name `vm-x86_64`, and what the kernel command line takes.

### Exceptions

A 1.x release may refuse a program that an earlier one built, in two cases only:

- **Soundness.** The compiler accepted a program that this document says is an error, or that breaks what the language guarantees (value semantics, memory safety, the capability rules). The fix refuses it.
- **Security.** A standard library function may stop doing something unsafe it did before, such as accepting a broken TLS version or a malformed certificate.

For both, the release notes name the change, `limen check` gives a fix where one can be written, and when the program is not a danger to run as it is, the change is a warning for at least one minor release before it is an error.

One thing a program can see may change with no such notice: an error of `IoError` that was `Failed` may become the variant that says it better, one there is or a new one (section 4). A `match` has an arm for that already, so the program still builds.

### Adding without breaking

Adding to the standard library breaks no one, by these rules. A module's new `pub` item is always named through the module (`json.parse`), so it never meets a program's own names. The prelude's types and the built-in functions are another matter, since a program's own type named like one is E0106: they gain new names only with a new edition. A new built-in method, added in a release later than the one that brought a file's edition, is hidden by a method of the same name that the file adds to that type itself (section 4, Methods): the file's own method is the one called there, with warning W0006, "`Str` now has a method `shout`; this file's own `shout` hides it", whose note says to rename it and its calls. Under the next edition the name is the built-in method's, and the clash is E0106, as it is for every method of the edition. A new method in an interface would break the types that satisfy it, so the standard library's interfaces gain none in 1.x.

### Deprecation

Something on its way out is deprecated: a standard library item with `@deprecated` (W0003), or a built-in method that was renamed (W0001). A deprecated item works, with its warning, in every 1.x release, under every edition that had it. A new edition may make its use an error (below), but only when the warning has been in a release for at least six months before that edition. It leaves the language completely only in a 2.0.

A package's own `@deprecated` items (section 4) follow whatever its author promises; the language only reports them.

### Editions

An edition is a set of changes that a package takes on when it asks for them, so that the language can change without breaking what built on it. A package says which edition it is written in, in its limen.toml:

```
[package]
name = "app"
edition = "2027"
limen = "1.2"
```

- **`edition`** is the edition the package's files are checked under. A package that names none is in `"2027"`, the edition of 1.0. Each package has its own: a dependency's files are checked under the edition of its own limen.toml, whatever the program's is, and the standard library under the latest. A later edition than this compiler knows is E0327, "edition `2031` needs a newer Limen than this one, which knows 2027 and 2029"; a string that is no edition at all is E0321.
- **`limen`** is the oldest release the package builds with, `"1.2"` or `"1.2.3"`. An older compiler refuses it with E0327, "this package needs Limen 1.2 or later; this is 1.0.3", rather than failing on whatever 1.2 added, and a dependency's limen.toml counts too ("dependency `kube` needs Limen 1.2 or later"); a value that is not two or three numbers is E0321. `limen --version` prints the compiler's release (`limen 1.0.3`). It is optional, and nothing checks that it is true: `limen` only reads it.
- **Every edition stays.** Every 1.x compiler checks every edition it has shipped. An edition is never dropped in 1.x, so a package never has to move.
- **Packages of different editions work together.** Types, functions, methods and interfaces cross between packages of different editions unchanged: an edition decides how code is written in the package, never what a value is or does once it leaves it.
- **Moving.** `limen fmt --edition` moves a package to the next edition: it applies a fix for every change the next edition makes, sets `edition` in limen.toml, and lists what it could not rewrite. A package that checks under its edition with no warnings moves without any change to how it runs.
- **When.** An edition comes in a minor release, at most one every two years, and only when there is something to change. Its changes are listed in ROADMAP.md before it ships, and editions are named for the year they ship.

What an edition may change, for the packages that ask for it:

- add keywords. A word that becomes a keyword can still be written as a name, so that code of the new edition can use an item an older package named with it;
- change syntax, when the old form has a fix that writes the new one;
- make a warning an error (a deprecated item, W0001, W0003, W0006), or a lint a warning;
- change what the prelude holds: what a file can name without `use`;
- change a default that every edition can also write out, so that the old behavior stays one explicit word away.

What an edition may not change:

- what a program does without telling it: every change is a compile-time error under the new edition, or something `limen fmt --edition` rewrites, never a program that builds under both and runs differently;
- the meaning of a type, or how a value of it behaves, since values cross between editions;
- the capability rules, which hold for every package of a program alike;
- the standard library. Every edition sees the same modules with the same items, though an edition may refuse a deprecated one;
- limen.toml and limen.lock, which a program has only one of each of, whatever the editions of its packages.

A change that needs any of these waits for 2.0.

## 21. Not yet

The core language is close to complete; what is missing is mostly around it.

- Platforms: no Windows (fibers, the poller and the sandbox are macOS and Linux only); `limen build --target` makes programs for Linux and for macOS on Apple silicon, not for Intel Macs, and WebAssembly (section 17), without C libraries but SQLite, sockets or more than one thread; `limen test` and `limen run` are for this machine only.
- Desktop windows (`ui`, section 19) are experimental on iOS, and on Linux there is no X11.
- Standard library: no compatibility normal forms (NFKC, NFKD) or locale-specific case rules in `unicode`; only gzip and round robin in `grpc`.
- Tooling: `limen fmt --edition` waits for a second edition to move to.
- Distribution: releases for macOS on Apple silicon (Homebrew) and Linux on x86-64 and arm64 (a signed apt repository, `.deb`s and tarballs).
- Language: conversions the compiler writes only for JSON, YAML, TOML, protobuf and SQL rows; a library writes any other over a type's shape (`@derive(shape)`), with its own words on fields (`@tag`).

[ROADMAP.md](ROADMAP.md) has the details, in order.
