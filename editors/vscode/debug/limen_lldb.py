"""How lldb shows Limen's values: `"box"`, `[1, 2, 3]`, `Some(4)`, `{"a": 1}`.

The extension loads it into the debugger. In a terminal's lldb:

    command script import .../limen_lldb.py

It reads what `limen build --dev` says of its types (dtype in
selfhost/mc.lmn), and must take any bits: a local that has no value yet, or
whose value is already freed, shows what is in its place.
"""
import lldb

# of a text or a list, in a summary; how deep a summary goes into a value
TEXT, ITEMS, DEPTH = 200, 8, 3
# more than this is not a length: the value is not there (yet)
SANE = 1 << 40


def body(v):
    """The struct of a value that is one, or a pointer to one."""
    v = v.GetNonSyntheticValue()
    return v.Dereference().GetNonSyntheticValue() if v.GetType().IsPointerType() else v


def name_of(v):
    t = v.GetType()
    return (t.GetPointeeType() if t.IsPointerType() else t).GetName() or ""


def field(v, name):
    return body(v).GetChildMemberWithName(name)


def number(v, name):
    f = field(v, name)
    n = f.GetValueAsSigned(-1) if f.IsValid() and f.GetError().Success() else -1
    return n if n <= SANE else -1


def word(v, offset):
    """The 64 bits `offset` into what a value the compiler says nothing of
    points to (a Map or Bytes, up to Limen 0.9.30)."""
    p = v.GetNonSyntheticValue()
    process, e = p.GetProcess(), lldb.SBError()
    at = process.ReadPointerFromMemory(p.GetLoadAddress(), e)
    n = process.ReadUnsignedFromMemory(at + offset, 8, e) if e.Success() and at else -1
    return n if e.Success() and 0 <= n <= SANE else -1


def quoted(raw, more):
    s = raw.decode("utf-8", "replace")
    out = "".join({'"': '\\"', "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t"}.get(c) or (c if c.isprintable() else "\\u{%x}" % ord(c)) for c in s)
    return '"%s%s"' % (out, "…" if more else "")


def read(v, n):
    """The first `n` bytes of a Str or Bytes, or None."""
    if n <= 0:
        return b"" if n == 0 else None
    e = lldb.SBError()
    raw = v.GetProcess().ReadMemory(field(v, "data").GetValueAsUnsigned(0), n, e)
    return raw if e.Success() else None


def is_text(v):
    return name_of(v) == "Str" and field(v, "data").IsValid()


def show(v, depth=0):
    """A value in one line."""
    name = name_of(v)
    if is_text(v):
        return text(v)
    if name == "Bytes":
        return data(v)
    if name.startswith("List["):
        return items(v, depth)
    if name.startswith("Map["):
        return entries(v, depth)
    if is_enum(v):
        return variant(v, depth)
    fields = list(body(v))
    if fields and v.GetType().GetTypeClass() == lldb.eTypeClassStruct:
        if depth >= DEPTH:
            return "…"
        if name.startswith("("):
            return "(%s)" % ", ".join(show(f, depth + 1) for f in fields)
        return "%s { %s }" % (name, ", ".join("%s: %s" % (f.GetName(), show(f, depth + 1)) for f in fields))
    return plain(v) or name


def plain(v):
    """A number or a Bool: lldb shows a byte as a character, and 0.1 as
    0.10000000000000001."""
    v = v.GetNonSyntheticValue()
    t = v.GetType()
    if t.GetBasicType() == lldb.eBasicTypeDouble:
        e = lldb.SBError()
        x = v.GetData().GetDouble(e, 0)
        if e.Success():
            return repr(x)
    if t.GetByteSize() == 1 and t.GetBasicType() != lldb.eBasicTypeBool:
        if t.GetBasicType() in (lldb.eBasicTypeUnsignedChar, lldb.eBasicTypeUnsignedInt):
            return str(v.GetValueAsUnsigned())
        return str(v.GetValueAsSigned())
    return v.GetValue() or ""


def text(v):
    n = number(v, "len")
    raw = read(v, min(n, TEXT))
    return "<freed or unset>" if raw is None else quoted(raw, n > TEXT)


def data(v):
    n = number(v, "len") if field(v, "len").IsValid() else word(v, 8)
    return "<freed or unset>" if n < 0 else "%d byte%s" % (n, "" if n == 1 else "s")


def length(v):
    """How many items a list has, or -1 if this is no list (yet)."""
    n, e = number(v, "len"), lldb.SBError()
    if n > 0:
        if n > number(v, "cap"):
            return -1
        v.GetProcess().ReadMemory(field(v, "data").GetValueAsUnsigned(0) + n - 1, 1, e)
    return n if e.Success() else -1


def items(v, depth=0):
    n = length(v)
    if n < 0:
        return "<freed or unset>"
    if depth >= DEPTH:
        return "[…]" if n else "[]"
    xs = [show(at(v, "data", i), depth + 1) for i in range(min(n, ITEMS))]
    return "[%s%s]" % (", ".join(xs), ", … %d in all" % n if n > ITEMS else "")


def at(v, name, i, label=None):
    """Element `i` of the array a field points to."""
    p = field(v, name)
    t = p.GetType().GetPointeeType()
    return p.CreateValueFromAddress(label or "[%d]" % i, p.GetValueAsUnsigned(0) + i * t.GetByteSize(), t)


def live(v, most):
    """The places of a map's first `most` entries: a removed one leaves a hole."""
    n = number(v, "n")
    if n <= 0:
        return []
    e = lldb.SBError()
    there = v.GetProcess().ReadMemory(field(v, "live").GetValueAsUnsigned(0), min(n, 1 << 16), e)
    return [i for i, x in enumerate(there) if x][:most] if e.Success() else []


def entries(v, depth=0):
    if not field(v, "keys").IsValid():
        n = word(v, 8)
        return "<freed or unset>" if n < 0 else "%d entr%s" % (n, "y" if n == 1 else "ies")
    n = number(v, "len")
    if n < 0:
        return "<freed or unset>"
    if depth >= DEPTH:
        return "{…}" if n else "{}"
    xs = ["%s: %s" % (show(at(v, "keys", i), depth + 1), show(at(v, "vals", i), depth + 1)) for i in live(v, ITEMS)]
    return "{%s%s}" % (", ".join(xs), ", … %d in all" % n if n > ITEMS else "")


def is_enum(v):
    t = v.GetType()
    t = t.GetPointeeType() if t.IsPointerType() else t
    return tagged(t)


def tagged(t):
    if t.GetTypeClass() != lldb.eTypeClassStruct or not t.GetNumberOfFields():
        return False
    f = t.GetFieldAtIndex(0)
    return f.GetName() == "tag" and f.GetType().GetTypeClass() == lldb.eTypeClassEnumeration


def held(v):
    """What an enum's variant holds."""
    tag = field(v, "tag").GetValue()
    return list(field(v, tag)) if tag and field(v, tag).IsValid() else []


def variant(v, depth=0):
    tag = field(v, "tag").GetValue()
    if not tag or not tag.isidentifier():
        return "<freed or unset>"
    xs = held(v)
    if not xs:
        return tag
    return "%s(%s)" % (tag, "…" if depth >= DEPTH else ", ".join(show(x, depth + 1) for x in xs))


def summary(v, _):
    try:
        return show(v)
    except Exception:  # bits that are no value
        return "<freed or unset>"


class Children:
    """What a value opens to: a list's items, a map's entries by key, and an
    enum's variant alone."""

    def __init__(self, v, _):
        self.v = v
        self.update()

    def update(self):
        self.kids, self.n, name = [], 0, name_of(self.v)
        try:
            if name.startswith("List["):
                self.n = max(length(self.v), 0)
            elif name.startswith("Map["):
                if field(self.v, "keys").IsValid():
                    self.kids = [at(self.v, "vals", i, "[%s]" % show(at(self.v, "keys", i))) for i in live(self.v, 1000)]
            elif is_enum(self.v):
                self.kids = held(self.v)
        except Exception:
            self.kids = []
        self.n = self.n or len(self.kids)
        return False

    def num_children(self, most=None):
        return self.n if most is None else min(self.n, most)

    def has_children(self):
        return self.n > 0

    def get_child_index(self, name):
        for i, k in enumerate(self.kids):
            if k.GetName() == name:
                return i
        return int(name.strip("[]")) if name.strip("[]").isdigit() else -1

    def get_child_at_index(self, i):
        if not 0 <= i < self.n:
            return None
        return self.kids[i] if self.kids else at(self.v, "data", i)


def enum_type(t, _):
    return tagged(t.GetPointeeType() if t.IsPointerType() else t)


def struct_type(t, _):
    """A struct or a tuple of the program: not one of C's, which names its
    fields the same but has no summary to lose."""
    return t.GetTypeClass() == lldb.eTypeClassStruct and t.GetNumberOfFields() > 0


def byte_type(t, _):
    return t.GetByteSize() == 1 and t.GetBasicType() in (lldb.eBasicTypeUnsignedChar, lldb.eBasicTypeSignedChar, lldb.eBasicTypeChar)


def byte(v, _):
    return plain(v)


def panic(debugger, _, out, __):
    """What a program stopped in the runtime's w_panic_c panics with."""
    frame = debugger.GetSelectedTarget().GetProcess().GetSelectedThread().GetFrameAtIndex(0)
    if frame.GetFunctionName() != "w_panic_c":
        return
    e = lldb.SBError()
    s = frame.GetThread().GetProcess().ReadCStringFromMemory(frame.FindRegister("arg1").GetValueAsUnsigned(), 4096, e)
    if e.Success() and s:
        out.AppendMessage(s)


def __lldb_init_module(debugger, _):
    def run(line):
        debugger.HandleCommand(line)

    me = __name__
    # the last one added is asked first
    run("type summary add -w limen -e --python-function %s.summary --recognizer-function %s.struct_type" % (me, me))
    run("type summary add -w limen --python-function %s.byte --recognizer-function %s.byte_type" % (me, me))
    for names in ("^Str$", "^Bytes$", r"^List\[.*\]$", r"^Map\[.*\]$"):
        run("type summary add -w limen -e --python-function %s.summary -x '%s'" % (me, names))
    for names in (r"^List\[.*\]$", r"^Map\[.*\]$"):
        run("type synthetic add -w limen --python-class %s.Children -x '%s'" % (me, names))
    run("type summary add -w limen -e --python-function %s.summary --recognizer-function %s.enum_type" % (me, me))
    run("type synthetic add -w limen --python-class %s.Children --recognizer-function %s.enum_type" % (me, me))
    run("type category enable limen")
    run("command script add -o -f %s.panic limen-panic" % me)
