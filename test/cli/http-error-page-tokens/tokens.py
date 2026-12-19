# The error pages' trimmed stylesheet in std/http.lmn keeps the tokens of
# src/design/limen.css (which comes from limen-book), light and dark.
import sys

http, css = (open(p).read() for p in sys.argv[1:3])


def tokens(text, start, stop):
    i = text.find(start)
    if i < 0:
        return {}
    i += len(start)
    j = text.find(stop, i)
    out = {}
    for d in text[i:j if j >= 0 else len(text)].split(";"):
        while "*/" in d:
            d = d.split("*/", 1)[1]
        d = d.strip()
        if d.startswith("--") and ":" in d:
            k, v = d.split(":", 1)
            out[k.strip()] = v.strip()
    return out


page_light = tokens(http, ":root \\{", "\\}")
page_dark = tokens(http, "dark) \\{ :root \\{", "\\}")
site_light = tokens(css, ":root {", "}")
site_dark = tokens(css, ':root:not([data-theme="light"]) {', "}")
differ = [k for k, v in page_light.items() if site_light.get(k) != v] + ["dark " + k for k, v in page_dark.items() if site_dark.get(k) != v]
assert len(page_light) >= 10 and len(page_dark) >= 5, (len(page_light), len(page_dark))
assert not differ, "differ from src/design/limen.css: " + ", ".join(differ)
print("same tokens")
