// The browser's half of a live page: it sends what people do to the server,
// and makes the page what the server then says it is.
(() => {
  const root = document.querySelector("[live-page]");
  if (!root) return;
  const version = root.getAttribute("live-page");

  // ---------- the page ----------

  // The attributes the server last gave an element. Only what the server
  // changes is changed here, so what people and other scripts did stays: text
  // that was typed, a <details> that was opened.
  const seen = new WeakMap();
  const isText = (el) => el.nodeName === "INPUT" && !["checkbox", "radio", "file"].includes(el.type);

  const given = (el) => {
    const all = Object.create(null);
    for (const a of el.attributes) all[a.name] = a.value;
    if (el.nodeName === "TEXTAREA") all["#text"] = el.textContent;
    return all;
  };
  const remember = (node) => {
    if (node.nodeType !== 1) return;
    seen.set(node, given(node));
    for (const el of node.querySelectorAll("*")) seen.set(el, given(el));
  };

  // Fields whose new value waits until the server has read what was typed.
  const late = new Set();
  const setValue = (el, value) => {
    if (waiting(el)) return late.add(el);
    late.delete(el);
    if (el.value !== value) el.value = value;
  };

  const change = (el, name, value) => {
    if (name === "#text") {
      el.defaultValue = value;
      return setValue(el, value);
    }
    if (value === undefined) el.removeAttribute(name);
    else el.setAttribute(name, value);
    if (name === "value" && isText(el)) setValue(el, value ?? "");
    if (name === "checked" && el.nodeName === "INPUT" && !kept(el)) el.checked = value !== undefined;
    if (name === "selected" && el.nodeName === "OPTION" && !kept(el)) el.selected = value !== undefined;
  };

  const sync = (el, to) => {
    const old = seen.get(el) || given(el);
    const now = given(to);
    for (const name in old) if (!(name in now)) change(el, name, undefined);
    for (const name in now) if (now[name] !== old[name]) change(el, name, now[name]);
    seen.set(el, now);
    if (el.nodeName !== "TEXTAREA" && !(el.hasAttribute("live-keep") && to.hasAttribute("live-keep"))) children(el, to);
  };

  const keyOf = (n) => (n.nodeType === 1 && (n.getAttribute("live-key") || n.id)) || null;
  const alike = (a, b) => a.nodeName === b.nodeName && a.namespaceURI === b.namespaceURI;
  const place = (parent, node, before) => {
    // moveBefore keeps the focus, a playing video and an <iframe>
    if (node.parentNode === parent && parent.moveBefore) parent.moveBefore(node, before);
    else parent.insertBefore(node, before);
  };
  const count = (nodes) => {
    const n = new Map();
    for (const c of nodes) if (!keyOf(c)) n.set(c.nodeName, (n.get(c.nodeName) || 0) + 1);
    return n;
  };
  const less = (n, node) => n.set(node.nodeName, (n.get(node.nodeName) || 0) - 1);

  // Make what is in `from` what is in `to`. Elements with a `live-key` or an
  // id are found by it wherever they went; the others are paired in order.
  const children = (from, to) => {
    const wanted = new Set();
    for (const c of to.childNodes) if (keyOf(c)) wanted.add(keyOf(c));
    const have = new Map();
    for (const c of [...from.childNodes]) {
      const k = keyOf(c);
      if (k && (!wanted.has(k) || have.has(k))) c.remove();
      else if (k) have.set(k, c);
    }
    const left = count(from.childNodes);
    const toCome = count(to.childNodes);
    let cur = from.firstChild;
    for (const t of to.childNodes) {
      const k = keyOf(t);
      let m = null;
      if (k) {
        m = have.get(k) || null;
        if (m && !alike(m, t)) {
          if (m === cur) cur = cur.nextSibling;
          m.remove();
          m = null;
        }
        if (m && m !== cur) {
          if (m.contains(document.activeElement)) {
            // move the others, so that it keeps the focus
            while (cur !== m) {
              const next = cur.nextSibling;
              from.appendChild(cur);
              cur = next;
            }
          } else place(from, m, cur);
        }
      } else {
        // step over elements that are gone: those of which there are more
        // here than are to come
        let c = cur;
        const over = [];
        while (c && !keyOf(c) && !alike(c, t)) {
          if (t.nodeType !== 1 || (c.nodeType === 1 && left.get(c.nodeName) <= (toCome.get(c.nodeName) || 0))) break;
          over.push(c);
          c = c.nextSibling;
        }
        if (c && !keyOf(c) && alike(c, t)) {
          for (const gone of over) {
            less(left, gone);
            gone.remove();
          }
          m = c;
          less(left, m);
        }
        less(toCome, t);
      }
      if (m) {
        cur = m.nextSibling;
        if (m.nodeType === 1) sync(m, t);
        else if (m.nodeValue !== t.nodeValue) m.nodeValue = t.nodeValue;
      } else {
        const made = document.importNode(t, true);
        from.insertBefore(made, cur);
        remember(made);
        if (made.nodeType === 1) {
          const focus = made.matches("[autofocus]") ? made : made.querySelector("[autofocus]");
          if (focus) focus.focus();
        }
      }
    }
    while (cur) {
      const next = cur.nextSibling;
      cur.remove();
      cur = next;
    }
  };

  // ---------- what the server sends ----------

  // The page's HTML as the server last sent it, as UTF-8.
  let page = new Uint8Array(0);
  const decoder = new TextDecoder();

  // `ops` are [keep, drop, add] in bytes: so much of the old page stays, so
  // much goes, so much of `fresh` comes. The rest of the old page stays.
  const patched = (ops, fresh) => {
    let size = page.length;
    for (const [, drop, add] of ops) size += add - drop;
    const out = new Uint8Array(size);
    let from = 0;
    let to = 0;
    let at = 0;
    for (const [keep, drop, add] of ops) {
      out.set(page.subarray(from, from + keep), to);
      out.set(fresh.subarray(at, at + add), to + keep);
      from += keep + drop;
      to += keep + add;
      at += add;
    }
    out.set(page.subarray(from), to);
    return out;
  };

  const receive = (data) => {
    const bytes = new Uint8Array(data);
    const line = bytes.indexOf(10);
    const head = JSON.parse(decoder.decode(bytes.subarray(0, line)));
    const fresh = bytes.subarray(line + 1);
    const answered = new Set();
    for (const [el, n] of sent) {
      if (n > head.n) continue;
      sent.delete(el);
      answered.add(el);
      el.removeAttribute("live-busy");
    }
    if (head.whole || head.ops) {
      page = head.whole ? fresh.slice() : patched(head.ops, fresh);
      const t = document.createElement("template");
      t.innerHTML = decoder.decode(page);
      starting = Boolean(head.whole);
      children(root, t.content);
    }
    if (head.whole) joined();
    starting = false;
    for (const el of late) {
      if (!el.isConnected) late.delete(el);
      else if (!waiting(el)) {
        const s = seen.get(el) || {};
        setValue(el, s["#text"] ?? s.value ?? "");
      }
    }
    // a box that tells the server of each click is what the server says, also
    // when that is what it was before
    for (const el of answered) {
      if (el.type === "checkbox" && el.isConnected && !waiting(el)) el.checked = "checked" in (seen.get(el) || {});
    }
    if (head.title !== undefined) document.title = head.title;
    for (const d of head.do || []) carryOut(d);
  };

  const go = (to) => {
    const u = new URL(to, location.href);
    if (u.protocol === "https:" || u.protocol === "http:") location.assign(u);
  };
  const reload = () => {
    // not again and again, should the server never be content
    const last = Number(sessionStorage.getItem("live-reload") || 0);
    const wait = Math.max(0, last + 10000 - Date.now());
    setTimeout(() => {
      sessionStorage.setItem("live-reload", Date.now());
      location.reload();
    }, wait);
  };
  const carryOut = ([what, a, b]) => {
    if (what === "go") go(a);
    else if (what === "load") {
      over = true;
      reload();
    } else if (what === "at") {
      history.replaceState(null, "", a);
      here = location.pathname + location.search;
    } else if (what === "clear") {
      const form = document.getElementById(a);
      if (form && form.reset) form.reset();
      dirty.delete(form);
    } else if (what === "focus") document.getElementById(a)?.focus();
    else if (what === "event") window.dispatchEvent(new CustomEvent("live:" + a, { detail: b }));
  };

  // ---------- what people do ----------

  let socket = null;
  let live = false; // the server has sent the page on this connection
  let once = false; // it has on some connection
  let over = false; // the page is about to be loaded anew
  let number = 0;
  let queue = []; // done before the first connection was there
  const sent = new Map(); // element -> the number of what it sent last
  const timers = new Map(); // element -> what it is about to send
  const dirty = new Set(); // forms with changes, told again after a reconnect

  // A new connection finds the page as it starts: what people had filled in
  // stays, and is told to the server next.
  let starting = false;
  const kept = (el) => starting && dirty.has(el.form || el.closest("form"));
  const waiting = (el) => kept(el) || sent.has(el) || timers.has(el) || (el.form && (sent.has(el.form) || timers.has(el.form)));

  const tell = (el, what) => {
    if (!live) {
      if (!once && queue.length < 20) queue.push([el, what]);
      return;
    }
    what.n = ++number;
    if (el) {
      sent.set(el, what.n);
      el.setAttribute("live-busy", "");
    }
    socket.send(JSON.stringify(what));
  };

  const fields = (el, button) => {
    const out = new URLSearchParams();
    if (el.nodeName === "FORM") {
      for (const [name, value] of new FormData(el)) if (typeof value === "string") out.append(name, value);
      if (button && button.name) out.append(button.name, button.value);
    } else if (el.name && !(["checkbox", "radio"].includes(el.type) && !el.checked)) {
      if (el.selectedOptions) for (const o of el.selectedOptions) out.append(el.name, o.value);
      else out.append(el.name, el.value);
    }
    return out.toString();
  };
  const bound = (e, name) => {
    const el = e.target instanceof Element ? e.target.closest("[" + name + "]") : null;
    return el && root.contains(el) ? el : null;
  };
  const sure = (el) => !el.hasAttribute("live-ask") || confirm(el.getAttribute("live-ask"));
  const plain = (e) => e.button === 0 && !(e.ctrlKey || e.metaKey || e.shiftKey || e.altKey);

  document.addEventListener("click", (e) => {
    const el = bound(e, "live-click");
    if (el) {
      if (el.nodeName === "A" && !plain(e)) return;
      if (el.nodeName !== "INPUT") e.preventDefault();
      if (!sure(el)) return e.preventDefault();
      return tell(el, { m: el.getAttribute("live-click"), f: fields(el) });
    }
    const link = bound(e, "live-link");
    if (link && plain(e) && link.origin === location.origin && !e.defaultPrevented) {
      e.preventDefault();
      history.pushState(null, "", link.href);
      moved(link);
    }
  });

  let here = location.pathname + location.search;
  const moved = (link) => {
    const now = location.pathname + location.search;
    if (now === here) return;
    here = now;
    tell(link, { u: now });
  };
  addEventListener("popstate", () => moved(null));

  document.addEventListener("submit", (e) => {
    const form = bound(e, "live-submit");
    if (!form || form !== e.target) return;
    e.preventDefault();
    // a second press while the first is under way is the same wish
    if (submitting.get(form) === sent.get(form) && sent.has(form)) return;
    if (!sure(form)) return;
    for (const el of [form, ...form.elements]) hush(el);
    tell(form, { m: form.getAttribute("live-submit"), f: fields(form, e.submitter) });
    submitting.set(form, sent.get(form));
  });
  const submitting = new WeakMap();

  const hush = (el) => {
    clearTimeout(timers.get(el));
    timers.delete(el);
  };
  document.addEventListener("input", (e) => {
    const el = bound(e, "live-change");
    if (!el) return;
    if (el.nodeName === "FORM") dirty.add(el);
    hush(el);
    const say = () => {
      timers.delete(el);
      if (el.isConnected) tell(el, { m: el.getAttribute("live-change"), f: fields(el) });
    };
    const wait = Number(el.getAttribute("live-wait") || 0);
    if (wait > 0) timers.set(el, setTimeout(say, wait));
    else say();
  });

  document.addEventListener("keydown", (e) => {
    const el = bound(e, "live-key-down");
    if (!el || e.isComposing) return;
    const keys = el.getAttribute("live-keys");
    if (keys && !keys.split(",").includes(e.key)) return;
    if (keys) e.preventDefault();
    tell(el, { m: el.getAttribute("live-key-down"), f: fields(el), k: e.key });
  });

  // ---------- the connection ----------

  let tries = 0;
  let retry = 0;
  let heard = 0;
  let asked = 0;
  let joinedAt = "";

  const joined = () => {
    live = true;
    once = true;
    tries = 0;
    clearTimeout(gone);
    root.removeAttribute("live-offline");
    for (const form of dirty) {
      if (!form.isConnected || !form.hasAttribute("live-change")) dirty.delete(form);
      else tell(form, { m: form.getAttribute("live-change"), f: fields(form) });
    }
    // the address changed while it connected
    if (here !== joinedAt) tell(null, { u: here });
    const before = queue;
    queue = [];
    for (const [el, what] of before) if (!el || el.isConnected) tell(el, what);
  };

  let gone = 0;
  const lost = (code) => {
    socket = null;
    if (over) return;
    if (live || !once) gone = setTimeout(() => root.setAttribute("live-offline", ""), 1500);
    live = false;
    for (const el of sent.keys()) el.removeAttribute("live-busy");
    sent.clear();
    // a server that stops sends everyone away at once: come back spread out
    const most = code === 1001 ? 1000 : Math.min(10000, 250 * 2 ** tries);
    tries++;
    clearTimeout(retry);
    retry = setTimeout(connect, most * (0.5 + Math.random() / 2));
  };

  const connect = () => {
    clearTimeout(retry);
    if (socket || over) return;
    const scheme = location.protocol === "https:" ? "wss://" : "ws://";
    joinedAt = here = location.pathname + location.search;
    const s = new WebSocket(scheme + location.host + here, "live-" + version);
    s.binaryType = "arraybuffer";
    socket = s;
    heard = Date.now();
    asked = 0;
    s.onmessage = (e) => {
      if (s !== socket) return;
      heard = Date.now();
      if (typeof e.data !== "string") receive(e.data);
    };
    s.onclose = (e) => {
      if (s === socket) lost(e.code);
    };
  };

  // The server answers a beat; one that does not for 15 seconds is not there.
  setInterval(() => {
    if (!socket) return;
    const now = Date.now();
    if (asked && heard < asked && now - asked > 15000) {
      const s = socket;
      lost(0);
      s.close();
    } else if (live && now - Math.max(heard, asked) > 25000) {
      asked = now;
      socket.send("");
    }
  }, 5000);
  const back = () => {
    if (!socket && document.visibilityState === "visible") connect();
  };
  addEventListener("online", back);
  document.addEventListener("visibilitychange", back);

  for (const c of root.childNodes) remember(c);
  connect();
})();
