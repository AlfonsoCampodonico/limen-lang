(* Diagnostics: one record per problem, rendered for humans or as JSON. *)
type severity = Error | Warning
type edit = { at : Span.t; replacement : string }
type fix = { fmsg : string; edits : edit list }

type t = {
  code : string;
  severity : severity;
  message : string;
  span : Span.t;
  notes : string list;
  fix : fix option;
}

(* Raised by the lexer and parser, which stop at the first error. *)
exception Fatal of t

let make ?(severity = Error) ?(notes = []) ?fix code span message =
  { code; severity; message; span; notes; fix }

(* Warnings are reported but do not stop a program from building or running. *)
let errors ds = List.filter (fun d -> d.severity = Error) ds
let warnings ds = List.filter (fun d -> d.severity = Warning) ds

let explanations = [
  "E0001", "The lexer found a character that is not part of Limen's syntax.";
  "E0002", "A string literal or interpolation was not closed before the end of the file.";
  "E0003", "The parser expected a different token here, or found a construct where it is not allowed (a list pattern in `let`, which needs `match`; `as _`). The message names what it expected.";
  "E0004", "Statements are separated by a newline or `;`. Two statements were found on the same line.";
  "E0005", "An integer literal does not fit in Int, or a hex (`0xff`) or binary (`0b1010`) literal has no digits or a digit its base does not have.";
  "E0006", "Unknown escape in a string. Valid escapes: \\n \\t \\r \\\\ \\\" \\{ \\} \\0, and \\u{...} with 1 to 6 hex digits for a Unicode character (\\u{e9} is é).";
  "E0007", "An interpolation `{...}` cannot be empty. Write `\\{` for a literal brace.";
  "E0008", "Every function parameter needs a type, for example `fn f(x: Int)`. Limen only infers types inside function bodies.";
  "E0009", "A multi-line string opens with `\"\"\"` at the end of a line, its text on the lines after, and closes with `\"\"\"` on a line of its own. The closing line's indentation is taken off every line, so no line may be indented less than it (a line of only spaces is fine). A line ending in `\\` joins the next one, so the last line cannot end in one.";
  "E0010", "Expressions, types and patterns nest at most 256 deep: each operand inside brackets, argument, list item, block, unary operator, interpolation, type argument and sub-pattern inside another counts one level. A chain is not nesting: `a + b + c`, `x.f().g()`, `x |> f |> g` and an `else if` ladder have their parts at the chain's own level. Name a part with `let` and use the name, or split the code into functions.";
  "E0011", "A chain has at most 50,000 links: the operators of `a + b + c ...` or a pipeline `x |> f |> g ...`, the calls, fields and indexes of `x.f().g() ...`, or the `else if`s of one ladder. Generated code past that splits the chain with `let` or into functions.";
  "E0101", "A name was used that is not a local variable, function or enum variant in scope.";
  "E0102", "A type name is not defined, or a struct literal or struct pattern names something that is not a struct (an enum is built and matched with its variants). Built-in types: Int, Float, Bool, Str, List, Array[T, N], Option, Result, IoError, Root, Net, Fs, Stdout, Stderr, Clock, Listen, Listener, Conn, Rand, Stdin, Env, Exec, Foreign, Handle, FileInfo.";
  "E0103", "The struct (or Root) has no field with this name. A struct pattern names the struct's own fields; a field promoted from an embedded struct is matched through the embedded field.";
  "E0104", "The enum has no such variant, or the variant name is ambiguous. Qualify it as `Enum.Variant`.";
  "E0105", "The type has no method with this name. User-defined types have no methods in phase 1; write a function that takes the value.";
  "E0106", "Something is defined twice: a type, function, field or variant, or a field is set twice in a struct literal or matched twice in a struct pattern. A struct, enum or interface cannot take the name of a built-in type or capability (`Env`, `Option`, `Int`, ...), which every program already has: name it something else.";
  "E0107", "A function, variant or pattern was given the wrong number of arguments.";
  "E0108", "Only functions and closures can be called.";
  "E0109", "A generic type was given the wrong number of type arguments, for example `List` instead of `List[Int]`, or a generic interface named without its arguments, `Container` instead of `Container[Int]`.";
  "E0110", "`self` names the receiver of a method: `fn area(self: Shape) -> Float` is called as `shape.area()`. It must be the first parameter, and its type a struct or enum declared in the program, or Int, Float, Bool, Str, List, Map, Option, Result or IoError. A method on one of those built-in types is private to its file, so it cannot be `pub`; capabilities, channels and arrays cannot get methods.";
  "E0111", "A type used for a bounded type parameter (of a function, struct or enum) does not satisfy the interface. Interfaces are satisfied structurally: the type needs every method the interface declares, with the same parameter and result types and the same `mut` markers, `self` included: a method declared `fn write(mut self: Buf, s: Str)` satisfies only `fn write(mut self, s: Str)`, and `fn count(self: Buf, n: Int)` does not satisfy `fn count(self, mut n: Int)`. Define the missing method as `fn name(self: T, ...)`. The built-in bounds `Ordered` (the type has `<`) and `Key` (the type can be a map key) have no methods: the type itself must be ordered, or a valid key.";
  "E0112", "Only struct and enum values can become `dyn Interface`, and only if they hold no capability, function or channel, directly or through the fields of the structs and enums inside them (`struct App { client: Client }` holds the `Net` of `struct Client { net: Net }`; the message names the path). A `dyn` value hides its concrete type, so it must not hide authority either; pass such values with a type parameter bounded by the interface instead: `fn show[T: Named](x: T)`.";
  "E0115", "A `defer` body runs while its block is being left, by falling off the end, `return`, `?`, `break`, `continue`, a panic or a cancellation. It cannot start another way out: no `return`, no `?`, and no `break` or `continue` for a loop outside it (a loop inside the body is fine). Handle errors inside it, for example with `??` or a `match`.";
  "E0116", "A type alias is another name for a type, so it cannot contain itself, directly or through other aliases: `type Tree = List[Tree]` would never end. Declare a struct or enum for a type that contains itself: `enum Tree { Leaf(Int), Node(List[Tree]) }`.";
  "E0114", "A struct holds its fields inline, so a struct that contains itself, directly or through other structs, tuples or arrays, would be infinitely large. Put the recursive part in an `Option`, an enum or a `List`, which store their contents indirectly: `struct Node { value: Int, next: Option[Node] }`. Limen has no `box`: those types already are the indirection.";
  "E0113", "Map keys must be Int, Str or Bool, or tuples, structs and enums made of them, so they hash and compare by value the same way in both backends. Float (NaN is not equal to itself), lists, maps and capabilities cannot be keys, nor can a struct or enum that holds one, however deeply; key the map by an id or a name instead. In a generic function, a type parameter can be a key once it has the bound `Key`: `fn index[K: Key, V](...)`.";
  "E0120", "A name is promoted from two embedded structs at the same depth, so `x.name` could mean either. In `struct C { A, B }` where both A and B have `name`, write `c.A.name` or `c.B.name`. Ambiguity is only an error where the name is used; the outer struct can also declare its own `name`, which comes first.";
  "E0121", "Only a struct can be embedded: `struct Admin { User, level: Int }`. An `Int`, an enum, a list or a type parameter needs a field name, as in `count: Int`.";
  "E0123", "A parameter's default value, `fn join(xs: List[Str], sep: Str = \", \")`, is a constant: a number, a plain string, `true`, `false`, `None` or `[]`. It is checked once, where the function is declared, so the parameter's type cannot use the function's type parameters. Only functions and methods declared with `fn` take defaults; foreign functions and interface methods do not. A `mut` parameter cannot have a default: its argument is a place the caller passes.";
  "E0124", "Two fields of one struct have the same key outside Limen. A field's key is its `@key`, `current_context: Str @key(\"current-context\")`, or else its name; json, yaml and sql read and write each field by its key, so `a: Int @key(\"b\"), b: Int` is refused. Give one of the fields another key. The same goes for protobuf numbers: two fields of one struct with the same `@field(n)`, or two variants of one enum with the same number (a variant without `@field` has its index), are refused, since protobuf reads each by its number.";
  "E0125", "An attribute's name is not one Limen knows. The set is closed: `@deprecated(\"message\")`, `@key(\"name\")`, `@field(n)`, `@encode` and `@decode`. A misspelt attribute is refused rather than ignored, so `@depracated(\"x\")` never silently drops the warning; write `@deprecated(\"x\")`.";
  "E0126", "An attribute is somewhere it does not apply. `@key(\"name\")` goes on a named struct field (an embedded struct has no key of its own). `@deprecated(\"message\")` goes on a function or method, a struct, an enum, an interface, a type alias, a named struct field or an enum variant, not on a test, a `use`, an embedded struct or an interface method. `@field(n)` goes on a named struct field or an enum variant with at most one value. `@encode` and `@decode` go on a plain function with a body, not a method, a foreign function or a test, and a function has at most one of them. Move it to the declaration it is about, or remove it.";
  "E0127", "One declaration has the same attribute twice. Each attribute is given at most once: keep one, as in `resource_version: Str @key(\"resourceVersion\")`.";
  "E0128", "An attribute's arguments are not the ones it takes. Arguments are literals only, and both attributes take one plain string on one line: `@deprecated(\"use load_all\")`, `@key(\"resourceVersion\")`. A key cannot be empty and neither can contain an interpolation; `@deprecated` with no message, `@key()` and `@key(\"a\", \"b\")` are refused. `@field` takes an integer: on a struct field or a variant with a value 1 to 536870911 and not 19000 to 19999, which protobuf keeps for itself, and on another variant 0 to 2147483647. On a field or a variant with a value it may also say how protobuf writes a number, `sint`, `fixed`, `sfixed` or `float`: `n: Int @field(3, sint)`. `@encode` and `@decode` take none.";
  "E0129", "An `@encode` or `@decode` function has the wrong shape. A type converts through a representation, a type json, yaml or sql already converts: `@encode fn to_text(x: Id) -> Str` takes the value and gives the representation, and `@decode fn from_text(s: Str) -> Result[Id, Str]` takes it back, its error a `Str`. The type is a struct or enum declared in the same module as the functions, and the representation is another type. A type with type parameters is converted for all of its arguments, by functions with the same type parameters and no bounds: `@encode fn items[T](x: Box[T]) -> List[T]`. A type has at most one of each, and when it has both they go through the same representation. The representation cannot hold the type again, directly or through other types (`@encode fn f(x: Tree) -> List[Tree]`), since converting it would never end.";
  "E0130", "A field's key outside Limen is written `@key(\"key\")` after the field's type: `ttl: Int @key(\"ttlMinutes\")`. The old form, `ttl: Int as \"ttlMinutes\"`, is no longer read. The fix rewrites it, and `limen fmt --write` rewrites every one in a file.";
  "E0122", "A named argument, `f(x, retries: 3)`, must name one of the callee's parameters, each parameter at most once, after all the positional arguments. Only functions and methods declared with `fn` (and interface methods) have parameter names: closures, function values, enum variants, built-in methods and functions, and foreign functions take their arguments by position. A parameter with a default value (`fn f(x: Int, retries: Int = 3)`) may be left out; every other parameter must be passed.";
  "E0201", "Type mismatch. The message shows the expected and the actual type. It is also an operator applied to a type that does not have it, such as `==` on functions, channels, `Atomic`s, `Shared`s, `dyn` values and capabilities, or on a value holding one of the others however deep (`[a] == [a]` for an Atomic `a`), and interpolating a value holding shared state; a value that holds a capability (in a field, a payload, a list...) cannot be compared either, since capabilities have no equality. The built-ins that compare values refuse the same types, naming the built-in and where the capability is held: `contains` on lists and arrays, `sort`, `chunk_by` (its keys), `list.index_of` and `assert_eq` (\"`contains` compares values, and `Logger` holds capability `Stdout` through `Logger.out`\"). A generic function that compares values of a type parameter, itself or through the generic functions it calls, refuses them the same way where it is used (\"`eq` compares values of `T`, and `Logger` holds capability `Stdout` through `Logger.out`\"). Compare something the value holds that is not a capability instead, as in `xs.any(|x| x.name == name)`.";
  "E0213", "An argument is written `mut place` exactly when its parameter is declared `mut`, so a call shows what it may change. `fn bump(mut n: Int) { n = n + 1 }` is called as `bump(mut k)`, with `k` a `let mut` variable, a field or an element; `fn show(n: Int)` is called as `show(k)`. The same holds for every callee that declares `mut` parameters: interface methods (`fn count(self, mut n: Int)`), foreign functions, closures (`|mut a: Acc|`) and function values, whose type marks them (`f: fn(mut Acc, Int)` is called as `f(mut acc, x)`); enum variants and built-in functions and methods take none. The receiver of a `mut self` method is written without the marker, `buf.add(1)`, and a value piped with `|>` cannot be passed as `mut`.";
  "E0214", "Two `mut` arguments of one call may not overlap, since the callee would change one place through two parameters: `swap(mut a, mut a)` and `fill(mut s, mut s.items)` are refused, as is `s.add(mut s.items)` for a `mut self` method. Distinct fields of one value do not overlap, `swap(mut p.x, mut p.y)`; two elements of one list or entries of one map always count as overlapping, since their indexes are not known when checking: take them out, call, and put them back. The other arguments of the call, outside closures, may not change one of its `mut` places either, through a `mut` argument or `push` of their own (`f(mut a, g(mut a))`) or by assigning it (`f(mut a, { a = 1; 2 })`), and an index of a `mut` place may not assign a variable that another index of the same place reads; make that call or assignment first, on its own line.";
  "E0215", "A method declared `mut self` can only be called, as in `buf.add(1)`, never used as a value (`let f = buf.add`): the value would hold a copy of `buf` and change only that. The same holds for a `mut self` method of an interface called on a bounded or `dyn` value. Call the method where it is needed, or wrap the call in a closure that takes the value as `mut`: `|mut b: Buf, x: Int| b.add(x)`. A function or method whose other parameters are `mut` is a value like any other, of a type that marks them: `let g = bump` has type `fn(mut Int)` and is called as `g(mut k)`.";
  "E0212", "`json.encode(x)` and `json.decode(s)` (and `yaml.encode(x)` and `yaml.decode(s)`, with `yaml.Node` in place of `json.Value`, and `toml.encode(x)` and `toml.decode(s)`, with `toml.Value`, `toml.encode` giving a `Result` since not every value is a TOML document) convert any type made of `Int`, the fixed-size integers (`Int8` to `Int32`, `UInt8` to `UInt64`, numbers in their range), `Float`, `Str`, `Bool`, `json.Value`, `Option`, `List`, `Map` with `Str` keys, tuples, and structs and enums of those; the compiler writes the conversion for each type they are used with. A type with an `@encode` function is encoded through it, and one with a `@decode` function decoded through it; converting such a type the other way, or through a representation the format has no form for, is refused too. So the type must be known where they are used: `let t: Todo = json.decode(s)?` says which type to read, and inside a generic function a type parameter is not enough, so convert where the type is known and pass the text. A type that holds a capability, a function, a channel, `Bytes`, an array or a `dyn` value has no JSON form; convert what it holds by hand, or keep that field out of the struct you convert. The sql module's `sql.decode(row)`, `db.all(text, params)`, `db.one(text, params)` and `sql.values(x)` work the same way, for a struct whose fields are `Int`, a fixed-size integer, `Float`, `Str`, `Bool`, `Bytes`, or an `Option` of one of those: `let todos: List[Todo] = db.all(\"SELECT ...\", [])?`. `protobuf.encode(x)` and `protobuf.decode(b)` convert a message, a struct whose fields all have `@field` numbers, made of `Int`, the fixed-size integers (`Int8` and `Int16` as int32, `UInt8` and `UInt16` as uint32), `Bool`, `Float`, `Str`, `Bytes`, other messages, enums without payloads, and `Option`, `List` and `Map` (with `Str` or integer keys) of those; a field without a number, a list of lists or a tuple is refused, naming it.";
  "W0001", "A built-in method was renamed: `map_err` is now `map_error`. The old name still works for now; `limen check --json` and the editor offer a fix that renames it.";
  "E0202", "`?` returns early with the error, so the enclosing function must return `Result` (or `Option`) with the same error type, or `Result[_, dyn Error]`, which any error type with a `message` method converts to (Str and IoError included). Convert errors by hand with `.map_error(...)`.";
  "E0203", "An `if` without `else` is a statement, so its block must have type `()`.";
  "E0204", "A `match` must cover every possible value. Add the missing arms or a `_` arm. An arm with an `if` guard covers nothing, because its guard may be false.";
  "E0205", "Variables are immutable unless declared with `let mut`. Parameters are immutable unless declared `mut`, pattern bindings are always immutable, and closures cannot modify captured variables because they capture by value. A `mut` parameter is a `mut` variable for the length of the call: `fn bump(mut n: Int) { n = n + 1 }`. The place passed to it, `bump(mut k)`, and the receiver of a `mut self` method, `buf.add(1)`, must be declared `mut` too.";
  "E0206", "A struct literal must set every field. A struct pattern must name every field too, unless it ends with `..`, which matches any value of the fields it leaves out: `Point { x: 0, .. }`.";
  "E0207", "The type of this value is not known at this point. Add a type annotation, for example `let xs: List[Int] = []`.";
  "E0208", "`break` and `continue` only work inside `while` and `for` loops (not inside closures).";
  "E0209", "Only variables, struct fields, list elements, map entries and the bytes of `Bytes` (and paths through them, such as `m[k].x`) can be assigned to. A method value such as `p.area` cannot, and a byte of `Bytes` is assigned to but cannot be passed as `mut`.";
  "E0210", "Every alternative of an or-pattern `A | B` must bind the same names, with the same types, because the arm's body uses them whichever alternative matched: `Circle(r) | Ring(r, _) => r` is fine, `Circle(r) | Point => r` is not. Give an alternative the missing name, or use `_` in all of them.";
  "E0211", "In a tuple assignment, `(a, b) = value`, the value must be a tuple with one item for each target on the left: `(x, p) = (1, 2)`, `(count, rest) = split(text)?`. Write `_` on the left for an item to ignore.";
  "W0004", "No longer reported. A field's key written `name: T as \"key\"`, the old form of `name: T @key(\"key\")`, was a warning; it is now refused, with E0130.";
  "W0002", "This arm (or this alternative of an or-pattern) can never match: the unguarded arms before it already match every value it would. Remove it, or move it above the arm that covers it. A guarded arm does not count as covering anything, since its guard may be false.";
  "W0003", "A use of an item marked `@deprecated(\"message\")`: a function or method, a type, an interface, a type alias, a struct field or an enum variant that its author is retiring. The message says what to use instead. Only uses from another file are reported; the file that declares the item can keep using it while it moves away. It is a warning: the program still builds and runs the same.";
  "E0301", "No longer reported. Capabilities could not be stored in struct or enum fields; now they can, and the authority a struct or enum holds through its fields is tracked through the types: a function taking `c: Client`, where `struct Client { net: Net }`, takes `Net` (`limen caps` shows `Net (via Client.net)`), a dependency's grant covers it (E0320), and such a value cannot become `dyn` (E0112), be a map key (E0113) or be compared (E0201).";
  "E0302", "Limen has no ambient I/O: there is no global print, open, http or clock. I/O goes through capability values. `main` receives `root: Root`; pass `root.stdout`, `root.stderr`, `root.fs`, `root.net` or `root.clock` to the functions that need them.";
  "E0303", "`main` must be `fn main(root: Root)`, `fn main(root: Root) -> Int` (the exit code), `fn main(root: Root) -> Result[(), E]` or `fn main(root: Root) -> Result[Int, E]`, with no type parameters. `root` may be left out.";
  "E0304", "No longer reported. Functions could not be stored in struct or enum fields; now they can, and a type holding one through its fields is treated as holding a function everywhere: no `dyn`, no map key, no `==`, and a function taking one runs callbacks.";
  "E0305", "Channels, `Atomic`s and `Shared` values cannot be stored in struct or enum fields: they are passed as parameters or captured by a closure, so whatever a function can change in place, or share with other tasks, shows in its parameters and captures. That holds however deep they are, and for the type arguments of a generic struct or enum: `Box[Atomic]` is refused where it is written, made (`Box { item: atomic(0) }`) or returned by a generic function. `Option`, `Result`, tuples, lists and maps may hold them.";
  "E0306", "A test can ask the runner for capabilities, and only these: `fs: Fs` (a fresh, writable temporary directory, removed after the test) and `clock: Clock` (the real clock), or `clock: virtual Clock` (a clock on virtual time, for tests only). Each at most once, for example `test \"saves\" (fs: Fs) { ... }`. For anything else, pass a fake through an interface.";
  "E0312", "The function given to `Shared.update` runs holding the value's lock, so it must not wait: no channel `send` or `recv`, `select`, `group`, `clock.sleep`, socket, stdin or program, and no use of a `Shared` (get, set or update of any one). This is checked in a closure literal passed to `update`; in functions it calls, a wait panics with `update must not wait`. Wait before or after the update, and compute only the new value inside it: `let n = c.recv() ?? 0` then `total.update(|t| t + n)`.";
  "E0310", "A group handle can only be used as `g.go(closure)`, directly in the group's body: it cannot be stored, passed, returned or captured by a closure.";
  "E0311", "Code inside a `group` block cannot leave it early with `return` or `?`, because every task must finish before the group returns its results.";
  "E0330", "A foreign declaration can only use types that cross to C: Int or Int64 (int64_t), Int8 to Int32 (int8_t to int32_t), UInt8 to UInt64 (uint8_t to uint64_t), Float (double), Bool (int), Str and Bytes (a pointer to the bytes, valid during the call), Handle (void *), a struct declared in the foreign block (`struct Div { quot: Int32, rem: Int32 }`, 1 to 8 fields of an integer type, Float, Bool or Handle), a callback `fn(A, B) -> R` (A and B of an integer type, Float, Bool, Str or Handle; R one of those but Str, or `()`), Out[T] of an integer type, Float or Handle for an out-parameter, and `mut p: T` with T an integer type, Float, Bool, Handle or a C struct for a parameter C reads and may write (`T *` in C; the call is `f(foreign, mut x)`). A callback does not take `mut` parameters, and a `mut` parameter goes before `...`. It returns one of those (not Bytes or a callback) or nothing. At most 8 integer-like and 8 Float values, each field of a struct counting as one. A variadic function (`fn printf(format: Str, ...) -> Int32`) has 1 to 6 integer-like parameters before `...` and at most 8 after it, of an integer type, Float, Bool, Str, Bytes or Handle (an argument narrower than C's int goes as an int, as C promotes it), and does not return a struct. `= \"name\"` after the signature names the C function, which must be a C identifier. `blocking fn` runs the call on another thread while the task waits, so a function declared blocking cannot take a callback (C may call one only on the calling task's thread, during the call), and the runtime's own helpers in library `limen` are never blocking.";
  "E0331", "A foreign function can only be called directly, as in `strlen(foreign, s)`; it cannot be stored, passed or returned as a value. Wrap it in a closure when you need one: `|s| strlen(foreign, s)`.";
  "E0332", "A callback passed to C is a top-level function, named as in `qsort(f, base, n, 8, compare)`. C calls it with its arguments alone, so it has nowhere to keep a closure's captured values: a closure, a function value in a variable, or a generic function cannot be passed. A callback may take a `Foreign` first, before what C passes: it gets the Foreign value the foreign call was given.";
  "E0333", "A foreign function is given a Foreign that was narrowed, where the compiler can see it, to other libraries: `let z = root.foreign.only(\"z\")` and then `sqlite3_open(z, ...)`. The call would panic at run time, since a Foreign grants calls only into its libraries. Narrow it to the library the function's foreign block names, or pass a Foreign that grants it. A Foreign whose libraries are not known where it is used (a parameter, say) is checked at the call instead.";
  "E0320", "A dependency's functions take a capability that limen.toml does not grant it. Limen has no ambient authority, so the capabilities in a dependency's signatures are all it can ever use. This counts the capabilities a channel it takes carries (`Chan[Stdout]`), those the methods of its type parameters' bounds reach (`fn f[T: Giver](x: T)` where `Giver.give` returns `Stdout`; the note names the method, `through Giver.give`), and those of the `dyn` interfaces such a method takes or returns, to any depth (`Outer.get` returning `dyn Inner`: `through Outer.get, Inner.give`), and those held by the structs and enums its functions take, through their fields: a function taking `c: Ctx` where `struct Ctx { fs: Fs }` takes `Fs`, and the note names the field (`through Ctx.fs`), so authority cannot be passed in a struct around the grant. Grant it with `caps = [\"net\"]` (net, fs, listen, stdout, clock) on its line in [dependencies], or use a dependency that needs less. No dependency can take Root. A dependency trusted with C ([trust] foreign) whose caps name C libraries, `caps = [\"foreign=z\"]`, may reach only those: a foreign block of another library, or a function that reaches one through a function taking a Foreign (another dependency's, say), is refused, naming the function and the library. Standard library modules are checked the same way against src/std/limen.toml; an error there is a bug in the standard library.";
  "E0321", "limen.toml could not be read. It has a [package] table with `name`, a [grants] table with the program's own grants (`fs = \"data:ro\"`, `net = [\"api.github.com\"]`, `exec = [\"git status|log\"]` for git with arguments starting `status` or `log`; net, fs, listen, env, exec and foreign), a [dependencies] table with lines like `json = { path = \"vendor/json\", caps = [] }`, and an [embed] table, `roots = [\"../assets\"]`, naming directories (each must exist) whose files the program may embed besides its own package's. Only the program's limen.toml can have [embed]: a dependency's that declares embed roots is this error too, since a dependency embeds only its own files.";
  "E0322", "A git dependency could not be fetched. Limen runs `git clone` on the URL in limen.toml and checks out its `tag` or `commit`; the message has git's own error. Check the URL, that the tag or commit exists, and that git is installed. The editor and agent servers never fetch: run `limen check FILE` once to fill the cache.";
  "E0323", "limen.lock does not match. limen.lock records the commit and a hash of the files of every git dependency; the cached copy is checked against it on every build, so a changed cache or a rewritten history is caught. Delete the cached directory named in the note to fetch it again, or delete the dependency's line from limen.lock to accept a new version on purpose.";
  "E0324", "A dependency trusted with C (named in [trust] foreign in limen.toml) declares C libraries that limen.lock did not record when it was trusted. Calling C is full trust, so a dependency update that starts using a new library stops the build. Review the change, then delete the dependency's `foreign NAME ...` line from limen.lock; the next build records the libraries it uses now.";
  "E0401", "A module could not be found. `use NAME` looks for NAME.lmn next to the importing file, then in the dependencies listed in limen.toml, then in the standard library. A qualified name such as `json.parse` needs `use json` in the same file.";
  "E0402", "The item is private to its module. Only items marked `pub` can be used from another module.";
  "E0403", "The module has no exported item with this name. The note lists what it exports.";
  "E0404", "A module name is not a value. Use one of its items, such as `json.parse(text)`.";
  "E0405", "`embed(\"path\")` and `embed_bytes(\"path\")` read a file when the program is compiled. The path must be a string literal, relative to the file that names it, and inside that file's package: the directory of its limen.toml (or of the main file when there is none), or a dependency's own directory. The program's own limen.toml can add directories its files may embed from, `[embed] roots = [\"../assets\"]` (relative to limen.toml); a dependency's never can. Use `embed` for UTF-8 text and `embed_bytes` for anything else; `embed_dir(\"public\")` takes every file under a directory (names starting with `.` are left out), and none of them may point outside the package. The standard library embeds nothing.";
  "L0001", "`limen lint`: a variable is bound and never read: a `let`, a `for` variable, a name in a pattern or a closure's parameter. The fix names it with a `_` in front (`_x`, or `x: _x` for a field named alone in a struct pattern), which is also how to say it is meant: a name that starts with `_` is never reported. A variable that is assigned counts as used. A function's parameters are not reported, but for a capability (L0003).";
  "L0002", "`limen lint`: a statement's value is a `Result` and nothing reads it, so when it is an `Err` nobody knows. Handle it with `?` or a `match`. The fix writes `let _ = ` in front, which is how to say the error does not matter here.";
  "L0003", "`limen lint`: a function takes a capability (`fs: Fs`, `out: Stdout`, ...) and never uses it, so its callers hand it authority it has no use for, and `limen caps` lists it. Remove the parameter and the argument its callers pass, or name it with a `_` in front to keep it. Not reported: a method an interface may ask for, a function used as a value (its parameters are the caller's to say), a test and a foreign function. It has no fix, since the callers change too.";
  "L0004", "`limen lint`: a `match` on a `Result` whose arms are `Ok(x) => x` and `Err(e) => { return Err(e) }`, or on an `Option` with `Some(x) => x` and `None => { return None }`, is what `?` says: `let v = work()?`. The fix writes it, with parentheses when the value needs them; a `match` with a comment inside is reported without a fix, so the comment is not lost.";
  "L0005", "`limen lint`: a `let`, a `for` variable or a name in a pattern has the name of a variable or parameter still in scope, and its value is not made from it, so one name means two unrelated things in one function. Making a new value of the old one under the same name is not reported (`let s = s.trim()`, `match x { Some(x) => ... }`), nor is a closure's parameter. Give it a name of its own, or one that starts with `_` to say the shadowing is meant. It has no fix: the name is yours to choose.";
  "E0901", "This feature is designed but not implemented yet.";
]

let explain code = List.assoc_opt code explanations

let jstr s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when Char.code c < 0x20 -> Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let jpos file off =
  let l, c = Source.line_col file off in
  Printf.sprintf {|{"line":%d,"col":%d,"offset":%d}|} l c off

let jspan (sp : Span.t) =
  Printf.sprintf {|{"file":%s,"start":%s,"end":%s}|} (jstr sp.file) (jpos sp.file sp.lo)
    (jpos sp.file sp.hi)

let to_json d =
  let fix =
    match d.fix with
    | None -> "null"
    | Some f ->
      Printf.sprintf {|{"message":%s,"edits":[%s]}|} (jstr f.fmsg)
        (String.concat ","
           (List.map
              (fun e -> Printf.sprintf {|{"span":%s,"replacement":%s}|} (jspan e.at) (jstr e.replacement))
              f.edits))
  in
  Printf.sprintf {|{"code":%s,"severity":%s,"message":%s,"span":%s,"notes":[%s],"fix":%s,"explain":%s}|}
    (jstr d.code)
    (jstr (match d.severity with Error -> "error" | Warning -> "warning"))
    (jstr d.message) (jspan d.span)
    (String.concat "," (List.map jstr d.notes))
    fix
    (jstr ("limen explain " ^ d.code))

let list_to_json ds = "{\"diagnostics\":[" ^ String.concat "," (List.map to_json ds) ^ "]}"

let render d =
  let b = Buffer.create 256 in
  let sev = match d.severity with Error -> "error" | Warning -> "warning" in
  Printf.bprintf b "%s[%s]: %s\n" sev d.code d.message;
  let file = d.span.file in
  if file <> "" then begin
    let l, c = Source.line_col file d.span.lo in
    Printf.bprintf b "  --> %s:%d:%d\n" file l c;
    let text = Source.line_text file l in
    let gutter = String.make (String.length (string_of_int l)) ' ' in
    let l2, c2 = Source.line_col file d.span.hi in
    let width = if l2 = l then max 1 (c2 - c) else max 1 (String.length text - c + 1) in
    Printf.bprintf b " %s |\n %d | %s\n %s | %s%s\n" gutter l text gutter
      (String.make (max 0 (c - 1)) ' ')
      (String.make width '^')
  end;
  List.iter (fun n -> Printf.bprintf b "  = note: %s\n" n) d.notes;
  (match d.fix with Some f -> Printf.bprintf b "  = help: %s\n" f.fmsg | None -> ());
  Buffer.contents b
