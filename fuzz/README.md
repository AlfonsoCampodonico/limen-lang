# Fuzzing

Fuzzers for what a program reads from strangers, and for the compiler, which must answer any malformed program with an ordinary diagnostic. Each takes a seed and a count, and ends with `N inputs, ..., K problems`, printing the first problems it found; `--seed` makes a run repeatable, and CI runs each with a new seed every time.

The runtime's readers, written in Limen:

- `json.lmn` mutates JSON and checks that `json.parse` never panics, and that whatever it accepts prints and reads back as the same value.
- `yaml.lmn` mutates the yaml-test-suite's inputs and checks that `yaml.parse` never panics, that no input takes more than a second, and that whatever parses prints with `yaml.stringify` and parses back to the same nodes (a NaN equal to a NaN). Without the `fs` grant it uses only the seeds written in it.
- `http.lmn` sends mutated requests to a real `http.Server` with short time limits, from 16 clients at once, and checks that the server never panics or hangs, and answers each connection with nothing or with well-formed 200, 400 or 408 responses.
- `formats.lmn` mutates URLs, query strings, CSV, base64, hex, UUIDs, ISO 8601 times, Unicode text and numbers. Nothing may panic or take long; whatever a reader accepts must print back to text it reads as the same value (`url.parse(u.to_str()) == Ok(u)`, `csv.parse(csv.write(rows))`, base64 and hex that decode only from their one encoding), and values made at random must survive the trip through text.
- `numbers.lmn` mutates integers and decimals written as text. `bigint.parse` and `decimal.parse` must never panic or take long, read exactly the texts they say they read, print back to text they read as the same number, and agree with `parse_int` and `parse_float` where those read the text too. Numbers made at random must keep the laws of arithmetic: what is added comes off again, a quotient times its divisor plus the remainder is the dividend, `<` is the sign of the difference, and a number rounded by each mode is within a unit of its last place, on the side the mode names.
- `regexes.lmn` compiles mutated patterns and searches random text with them. Nothing may panic or take long, and the results must hold together: `matches` agrees with the pattern between `\A` and `\z`, a match's offsets name its text, `find_all` gives matches in order without overlaps, `split` and `replace` put the text back together, an escaped string matches itself, and `(?:p)`, `(p)` and `p|p` find what `p` finds.
- `inflate.lmn` compresses data at random levels and damages the result: gzip, zlib and deflate must give back what went in and refuse a maximum one byte short, damaged streams must give an error or data within the maximum, and `fold_gunzip` must agree with `gunzip`. With a grant of `test/zoneinfo`, it damages TZif zone files too, which must give a zone or an error, and the zone must answer about any moment and local time without a panic.
- `ws/frames.lmn` upgrades connections to a WebSocket server that echoes, and sends masked frames in random sizes and fragments, with pings and a close. Untouched, every message must come back whole and every ping get its pong; damaged, the server must never panic or hang and must send only well-formed frames; a message in 200,000 one-byte fragments must not take long. It is in a directory of its own, where `use http` is the standard library's and not `http.lmn`.
- `readers.lmn` is written as fuzz tests (`fuzz "..." for all (...)`), which `limen test --fuzz` runs with inputs guided by the code they reach. TOML, HPACK, QPACK, protobuf and gRPC's percent encoding must never panic on what they read, and must print what they accept back to text or bytes that they read as the same value.

```bash
limen test fuzz/readers.lmn --fuzz --fuzz-time 1m
limen build fuzz/json.lmn -o /tmp/fj && /tmp/fj --seed 1 -- 300000
limen build fuzz/yaml.lmn -o /tmp/fy && /tmp/fy --grant fs=test/yaml-suite:ro --seed 1 -- 1000000
limen build fuzz/http.lmn -o /tmp/fh && /tmp/fh --grant listen=127.0.0.1:0 --grant net=127.0.0.1 --seed 1 -- 20000
limen build fuzz/formats.lmn -o /tmp/ff && /tmp/ff --seed 1 -- 1000000
limen build fuzz/numbers.lmn -o /tmp/fn && /tmp/fn --seed 1 -- 200000
limen build fuzz/regexes.lmn -o /tmp/fr && /tmp/fr --seed 1 -- 20000
limen build fuzz/inflate.lmn -o /tmp/fi && /tmp/fi --grant fs=test/zoneinfo:ro --seed 1 -- 400000
limen build fuzz/ws/frames.lmn -o /tmp/fw && /tmp/fw --grant listen=127.0.0.1:0 --grant net=127.0.0.1 --seed 1 -- 16000
```

With `LIMEN_LEAKCHECK=1`, a native fuzzer also says at exit how many objects it left alive, which should be none.

The front end had a fuzzer of its own, in OCaml (`front/fuzz_front.ml`), that checked the self-hosted compiler against the OCaml one; it went with the OCaml compiler. `formats.lmn` still mutates the readers of outside data.
