"""Keys typed at a terminal: what the REPL makes of them."""
import os, pty, re, select, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm"
    os.execvp("limen", ["limen", "repl"])


def until(text, limit=30):
    """What is printed up to `text` and the prompt after it, which comes
    once the terminal is ready for keys (a program that reads a line has none)."""
    seen, end = b"", time.time() + limit
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                seen += os.read(fd, 65536)
            except OSError:
                break
        elif text in seen and (text == b". " or text.endswith(b"\x1b[K\r\n") or b"> " in seen[seen.index(text) :]):
            return seen.decode()
    sys.exit("no %r in %r" % (text, seen))


def results(keys, text="> "):
    """The lines the REPL prints after `keys`, without the ones it draws."""
    os.write(fd, keys.encode())
    return [l for l in until(text.encode()).replace("\r\n", "\n").split("\n") if l and not re.match("\r?[>.] |\r", l)]


print("banner:", "Limen" in until(b"> "))
print("value:", results("1 + 2\r", "3\r\n"))
print("left, insert:", results("12\x1b[D+\r", "3\r\n"))
print("up twice:", results("\x1b[A\x1b[A\r", "3\r\n"))
print("home, end:", results('b"\x01"a\x05\r', '"\r\n'))
print("ctrl-w, ctrl-u, backspace:", results('lost\x15"one two\x17threes\x7f"\r', '"\r\n'))
print("a character of two bytes:", results('"é\x7fè"\r', '"\r\n'))
print("ctrl-c drops:", results("fn f() {\r", ". ") + results("\x03", "> "))
print("pasted:", results("let a = 40\nlet b = 2\na + b\n", "42\r\n"))
print("the program's own line:", results("root.stdin.read_line()\r", ")\x1b[K\r\n") + results("typed\r", ")\r\n"))
os.write(fd, b"\x04")
# macOS keeps a process whose last output to the terminal is not read
try:
    while os.read(fd, 65536):
        pass
except OSError:
    pass
print("ctrl-d:", os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
