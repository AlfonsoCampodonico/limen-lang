#!/usr/bin/env python3
"""Renders edits of made-up files and compares every frame and the sound with
the rules in README.md. Needs ffmpeg with libx264 and libass.

    python3 render_check.py PATH_TO_THE_BUILT_PROGRAM
"""
import json, math, os, struct, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

EDIT = os.path.abspath(sys.argv[1])
os.chdir(tempfile.mkdtemp(prefix="edit-check-"))
RATE = 48000
failed = []


def ok(name, good, why=""):
    print(("ok    " if good else "FAIL  ") + name + ("" if good else f": {why}"), flush=True)
    if not good:
        failed.append(name)


def ff(*args):
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", *args], check=True)


def out(*args):
    return subprocess.run(["ffmpeg", "-v", "error", "-nostdin", *args, "-"], check=True, capture_output=True).stdout


def video(name, fps, size, seconds, sound, *codec):
    """Each picture has its number in it, as ten bars, the ones white."""
    lum = r"geq=lum='if(mod(floor(N/pow(2\,floor(X*10/W)))\,2)\,235\,16)'"
    ff("-f", "lavfi", "-i", f"color=black:s={size}:r={fps}:d={seconds},format=gray,{lum},format=yuv420p",
       "-f", "lavfi", "-i", sound, "-t", str(seconds), "-c:v", "libx264", "-crf", "12", "-g", "48", *(codec or ("-c:a", "aac", "-b:a", "192k")), name)


def frames(name, w, h):
    d = out("-i", name, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "gray")
    return [d[i:i + w * h] for i in range(0, len(d), w * h)]


def number(frame, w, h, x=0, wide=None, y=None):
    y = h // 2 if y is None else y
    return sum((frame[y * w + x + int((k + 0.5) * (wide or w) / 10)] > 126) << k for k in range(10))


def sound(name):
    d = out("-i", name, "-map", "0:a:0", "-ac", "2", "-f", "f32le")
    return struct.unpack(f"<{len(d) // 4}f", d)[::2]


def rms(x, a, b):
    s = x[int(a * RATE):int(b * RATE)]
    return math.sqrt(sum(v * v for v in s) / max(1, len(s)))


def render(edit, name, good=True):
    with open(name + ".json", "w") as f:
        json.dump(edit, f)
    r = subprocess.run([EDIT, "render", name + ".json", name], capture_output=True, text=True)
    if good and r.returncode:
        raise Exception(r.stderr)
    return r


def frame(fps, t):
    return math.floor(t * fps + 0.5)


def shown(file_fps, start, i, fps):
    """The file's pictures that may be at a clip's frame i: the last that begins
    before, and at a tie the next, since files round their times."""
    t = start + (i + 0.5) / fps
    return {math.ceil((t + d) * file_fps) - 1 for d in (-0.0006, 0.0006)}


def near(a, b, part=0.03):
    return abs(a - b) <= part * max(abs(b), 0.001)


# file, its speed, its size, where its bars are in 640x360
FILES = {
    "a.mp4": (30, "640x360", (0, 640)), "b.mp4": (60, "640x480", (80, 480)), "c.mkv": (24000 / 1001, "1280x720", (0, 640)),
    "a.ts": (30, "640x360", (0, 640)), "d.webm": (25, "640x360", (0, 640)),
}


def cuts(fps, name):
    clips = [("a.mp4", 1, 3), ("b.mp4", 2.51, 4), ("c.mkv", 0.5, 2.03), ("a.ts", 6.7, 8.1), ("d.webm", 3.333, 5), ("a.mp4", 0, 1.01), ("b.mp4", 7.5, 8)]
    render({"width": 640, "height": 360, "fps": fps, "pictures": [{"clips": [{"file": f, "from": a, "to": b} for f, a, b in clips]}]}, name)
    real = {29.97: 30000 / 1001, 23.976: 24000 / 1001}.get(fps, fps)
    fr, at, bad = frames(name, 640, 360), 0.0, []
    for f, a, b in clips:
        first, after = frame(real, at), frame(real, at + b - a)
        speed, _, (x, wide) = FILES[f]
        for i in range(after - first):
            want, got = shown(speed, a, i, real), number(fr[first + i], 640, 360, x, wide)
            if got not in want:
                bad.append((f, first + i, want, got))
        at += b - a
    ok(f"every frame of seven cuts at {fps}", not bad and len(fr) == frame(real, at), f"{len(fr)} frames, {bad[:5]}")


def layers():
    box = {"x": 0.5, "y": 0.5, "width": 0.5, "height": 0.5}
    render({"width": 640, "height": 360, "background": "#808080", "pictures": [
        {"clips": [{"file": "white.png", "at": 1, "to": 2, "picture": {"fit": "stretch", "fade_in": 0.5, "fade_out": 1}}]},
        {"clips": [{"file": "white.png", "at": 0, "to": 1, "picture": {"fit": "cover", "box": box, "opacity": 0.5}},
                   {"file": "a.mp4", "at": 3, "from": 2, "to": 4, "picture": {"box": box}, "sound": {"mute": True}}]},
    ]}, "layers.mp4")
    fr = frames("layers.mp4", 640, 360)
    grey, white = fr[0][0], 255
    at = lambda n, x, y: fr[n][y * 640 + x]
    fade = [at(30 + i, 20, 20) for i in range(60)]
    want = [grey + (white - grey) * min(1, i / 15) * min(1, (60 - i) / 30) for i in range(60)]
    ok("a picture fades in a straight line", all(abs(a - b) < 3 for a, b in zip(fade, want)), [(a, round(b)) for a, b in zip(fade, want)])
    ok("a picture half there, in its box", abs(at(5, 480, 270) - (grey + white) / 2) < 3 and at(5, 300, 270) == grey and at(5, 480, 170) == grey and at(30, 480, 270) == grey)
    small = [number(fr[90 + i], 640, 360, 320, 320, 270) for i in range(60)]
    ok("a video in a box, over nothing", len(fr) == 150 and small == [60 + i for i in range(60)] and at(100, 20, 20) == grey, small)


def many():
    """More shots than one ffmpeg gets: a talk with cutaways in front, which
    hide a small picture between the two, and a fade that goes on for long."""
    away = [{"file": "b.mp4", "at": 0.3 + i * 0.4, "from": i * 0.2, "to": i * 0.2 + 0.2, "picture": {"fit": "stretch"}, "sound": {"mute": True}} for i in range(24)]
    box = {"x": 0, "y": 0, "width": 0.25, "height": 0.25}
    render({"width": 640, "height": 360, "fps": 29.97, "pictures": [
        {"clips": [{"file": "a.mp4"}]},
        {"clips": [{"file": "white.png", "at": 1, "to": 8, "picture": {"box": {**box, "width": 0.140625}, "fade_in": 4, "fade_out": 2}}]},
        {"clips": away}]}, "many.mp4")
    real = 30000 / 1001
    fr, bad = frames("many.mp4", 640, 360), []
    for n, f in enumerate(fr):
        want = shown(30, 0, n, real)
        for c in away:
            first, after = frame(real, c["at"]), frame(real, c["at"] + 0.2)
            if first <= n < after:
                want = shown(60, c["from"], n - first, real)
        corner, first, last = f[640 * 20 + 40], frame(real, 1), frame(real, 9)
        cut = any(frame(real, c["at"]) <= n < frame(real, c["at"] + 0.2) for c in away)
        part = min(1, (n - first) / 120, (last - n) / 60) if first <= n < last and not cut else 0
        bar = f[640 * 340 + 40]
        if number(f, 640, 360) not in want or abs(corner - (bar + (255 - bar) * part)) > 6:
            bad.append((n, number(f, 640, 360), want, corner, bar, round(part, 2)))
    ok("every frame of an edit made in parts", len(fr) == 300 and not bad, (len(fr), bad[:5]))
    x = sound("many.mp4")
    ok("its sound is whole", all(near(rms(x, t, t + 0.5), 0.0884) for t in range(1, 9)), [round(rms(x, t, t + 0.5), 4) for t in range(1, 9)])


def sounds():
    render({"sounds": [{"volume": 0.5, "clips": [
        {"file": "loud.wav", "at": 1, "from": 2, "to": 4, "sound": {"volume": 0.8, "fade_in": 0.5, "fade_out": 1}}, {"file": "loud.wav", "at": 4, "to": 5}]}]}, "s.wav")
    x = sound("s.wav")
    want = lambda t: 0.5 * 0.4 * min(1, t / 0.5) * min(1, (2 - t) / 1)
    ok("volume and fades of a sound, to the sample", len(x) == 9 * RATE and max(map(abs, x[:RATE])) < 1e-4 and max(map(abs, x[3 * RATE:4 * RATE])) < 1e-4
       and all(abs(x[int((1 + t / 50) * RATE)] - want(t / 50)) < 0.002 for t in range(100)) and abs(x[5 * RATE] - 0.25) < 0.001,
       [(round(x[int((1 + t / 10) * RATE)], 3), round(want(t / 10), 3)) for t in range(20)])
    render({"sounds": [{"clips": [{"file": "loud.wav"}]}, {"clips": [{"file": "loud.wav"}]}, {"clips": [{"file": "loud.wav"}]}]}, "sum.wav")
    top = max(sound("sum.wav"))
    ok("too much sound is held at full scale", 0.95 < top <= 1.0, top)
    for kind in ["m4a", "mp3", "flac", "opus", "ogg"]:
        render({"sounds": [{"clips": [{"file": "tone.wav", "to": 2}]}]}, "k." + kind)
        y = sound("k." + kind)
        ok(f"sound alone as .{kind}", near(rms(y, 0.5, 1.5), 0.125 / math.sqrt(2), 0.05) and abs(len(y) / RATE - 2) < 0.06, len(y) / RATE)


def ducks():
    voice = {"clips": [{"file": "tone.wav", "at": 3, "to": 3}]}
    music = {"duck": True, "clips": [{"file": "low.wav", "to": 9}]}
    render({"sounds": [voice, music]}, "duck.wav")
    render({"sounds": [voice, {**music, "duck": False}]}, "flat.wav")
    # the music alone, by taking the voice's tone out
    def low(name):
        d = out("-i", name, "-af", "lowpass=300,lowpass=300,lowpass=300", "-ac", "2", "-f", "f32le")
        x = struct.unpack(f"<{len(d) // 4}f", d)[::2]
        return [rms(x, a, b) for a, b in [(1, 2.5), (4, 5.5), (7.5, 8.5)]]
    a, b = low("duck.wav"), low("flat.wav")
    ok("music gets quieter under a voice, and comes back", near(a[0], b[0]) and a[1] < b[1] * 0.4 and near(a[2], b[2], 0.05), (a, b))


def together(kind):
    # a click and a white picture at the same moment of the file
    render({"width": 320, "height": 180, "pictures": [{"clips": [{"file": "flash." + kind, "at": 0.7, "from": 1.3, "to": 4}, {"file": "flash." + kind, "from": 1.9, "to": 3}]}]}, f"sync-{kind}.mp4")
    fr, x = frames(f"sync-{kind}.mp4", 320, 180), sound(f"sync-{kind}.mp4")
    seen = [i / 30 for i in range(1, len(fr)) if fr[i][9000] > 126 and fr[i - 1][9000] <= 126]
    loud = [i for i in range(len(x)) if abs(x[i]) > 0.25]
    heard = [i / RATE for k, i in enumerate(loud) if k == 0 or i - loud[k - 1] > RATE / 4]
    ok(f"picture and sound of .{kind} stay together", len(seen) == len(heard) == 2 and all(abs(a - b) < 0.02 for a, b in zip(seen, heard)), (seen, heard))


def words():
    with open("t.srt", "w") as f:
        f.write("1\n00:00:01,000 --> 00:00:02,000\nHello <i>there</i>, you\n")
    base = {"width": 640, "height": 360, "fps": 29.97, "pictures": [{"clips": [{"file": "black.png", "to": 5}]}]}
    title = {"text": "Ten {minutes} \\N", "at": 2.5, "length": 1, "y": 0.2, "size": 0.2}
    render({**base, "titles": [title], "captions": {"file": "t.srt"}}, "w.mp4")
    fr = frames("w.mp4", 640, 360)
    top = [i for i, f in enumerate(fr) if max(f[:640 * 150]) > 180]
    low = [i for i, f in enumerate(fr) if max(f[640 * 250:]) > 180]
    ok("a title is on exactly its frames", top == list(range(75, 105)), top)
    ok("captions are at the bottom, in their time", abs(low[0] - 30) <= 1 and abs(low[-1] - 59) <= 1, low)
    for kind in ["mp4", "mkv", "webm"]:
        name = "soft." + kind
        render({**base, "captions": {"file": "t.srt", "burn": False}}, name)
        ok(f"captions as a track of .{kind}", "Hello" in out("-i", name, "-map", "0:s:0", "-f", "srt").decode() and max(frames(name, 640, 360)[40]) < 30)


def odd_files():
    render({"width": 640, "height": 360, "pictures": [{"clips": [{"file": "turned.mp4", "to": 1}, {"file": "grows.ts", "to": 4}]}]}, "odd.mp4")
    fr = frames("odd.mp4", 640, 360)
    # upright it is 202 wide, and its bars lie across
    bars = [fr[7][int((k + 0.5) * 36) * 640 + 320] > 126 for k in range(10)]
    ok("a video that a phone has turned is upright", bars in ([k < 3 for k in range(10)], [k > 6 for k in range(10)]) and fr[7][20 * 640 + 210] == fr[7][0], bars)
    ok("a file whose size changes in the middle goes on", all(max(f) > 180 for f in fr[31:]) and number(fr[149], 640, 360) == 59, number(fr[149], 640, 360))
    red = out("-i", "red.mp4", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv444p")
    render({"width": 1280, "height": 720, "pictures": [{"clips": [{"file": "red.png", "to": 1}, {"file": "red.mp4", "to": 1}]}]}, "red-out.mp4")
    pix = lambda t: (lambda d: [d[k * 1280 * 720 + 400000] for k in range(3)])(out("-ss", str(t), "-i", "red-out.mp4", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv444p"))
    ok("red stays red", all(abs(a - b) < 3 for t in (0.5, 1.5) for a, b in zip(pix(t), (63, 102, 240))), (pix(0.5), pix(1.5)))


def hdr():
    """The white of HLG video, 75% of its range, is close to the usual white."""
    ff("-f", "lavfi", "-i", "color=white:s=640x360:d=1,format=yuv420p10le,geq=lum=721:cb=512:cr=512,setparams=range=tv:color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc",
       "-c:v", "libx264", "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc", "hlg.mp4")
    r = render({"width": 640, "height": 360, "pictures": [{"clips": [{"file": "hlg.mp4"}]}]}, "sdr.mp4")
    white = frames("sdr.mp4", 640, 360)[10][9000]
    ok("the white of HDR video is white" + (" (without zscale)" if "note:" in r.stderr else ""), white > 175, (white, r.stderr[-200:]))


def refused():
    r = render({"pictures": [{"clips": [{"file": "none.mp4"}]}]}, "no.mp4", False)
    ok("a file that is not there", r.returncode == 1 and "none.mp4" in r.stderr and not os.path.exists("no.mp4"), r.stderr)
    r = render({"pictures": [{"clips": [{"file": "a.mp4"}]}]}, "no.xyz", False)
    ok("an ending that says nothing", r.returncode == 1 and "must end in" in r.stderr, r.stderr)
    ok("nothing is left beside the output", not os.path.exists(".part-no.mp4"))


def joined():
    subprocess.run([EDIT, "join", "--fade", "0.5", "fade.mp4", "a.mp4@0-2", "b.mp4@1-3", "a.mp4@4-6"], check=True, capture_output=True)
    fr, x = frames("fade.mp4", 640, 360), sound("fade.mp4")
    ok("a join with cross-fades", len(fr) == 150 and number(fr[10], 640, 360) == 10 and number(fr[149], 640, 360) == 179 and rms(x, 1.6, 1.9) > 0.05, len(fr))


jobs = [
    lambda: video("a.mp4", 30, "640x360", 10, "sine=440:r=44100"), lambda: video("b.mp4", 60, "640x480", 8, "sine=880:r=48000"),
    lambda: video("c.mkv", "24000/1001", "1280x720", 8, "anoisesrc=a=0.1:r=48000"),
    lambda: video("d.webm", 25, "640x360", 6, "sine=600:r=48000", "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "2M", "-c:a", "libopus"),
    lambda: ff("-f", "lavfi", "-i", "color=white:s=64x64", "-frames:v", "1", "white.png"), lambda: ff("-f", "lavfi", "-i", "color=black:s=64x64", "-frames:v", "1", "black.png"),
    lambda: ff("-f", "lavfi", "-i", "color=red:s=1280x720,format=rgb24", "-frames:v", "1", "red.png"),
    lambda: ff("-f", "lavfi", "-i", "color=red:s=1280x720:d=2,format=rgb24", "-vf", "scale=out_color_matrix=bt709,format=yuv420p", "-c:v", "libx264", "red.mp4"),
    lambda: ff("-f", "lavfi", "-i", "aevalsrc=0.5:s=48000:d=5", "loud.wav"), lambda: ff("-f", "lavfi", "-i", "sine=1500:r=44100:d=10", "tone.wav"),
    lambda: ff("-f", "lavfi", "-i", "sine=100:r=48000:d=10", "low.wav"),
    lambda: ff("-f", "lavfi", "-i", "color=black:s=320x180:r=30:d=5,format=gray,geq=lum='if(lt(mod(N,60),3),235,16)'", "-f", "lavfi", "-i", "aevalsrc='if(lt(mod(t,2),0.1),0.5*sin(6283*t),0)':s=48000:d=5",
               "-pix_fmt", "yuv420p", "-c:v", "libx264", "-c:a", "aac", "flash.mp4"),
]
with ThreadPoolExecutor() as pool:
    list(pool.map(lambda j: j(), jobs))
    ff("-i", "a.mp4", "-c", "copy", "a.ts")
    ff("-i", "flash.mp4", "-c", "copy", "flash.ts")
    ff("-i", "flash.mp4", "-c", "copy", "flash.mkv")
    ff("-display_rotation", "90", "-i", "a.mp4", "-c", "copy", "turned.mp4")
    ff("-i", "a.mp4", "-t", "2", "-c:v", "libx264", "-c:a", "copy", "g1.ts")
    ff("-i", "a.mp4", "-t", "2", "-vf", "scale=320:180", "-output_ts_offset", "2", "-c:v", "libx264", "-c:a", "copy", "g2.ts")
    with open("grows.ts", "wb") as f:
        f.write(open("g1.ts", "rb").read() + open("g2.ts", "rb").read())
    tests = [lambda: cuts(30, "30.mp4"), lambda: cuts(29.97, "2997.mp4"), lambda: cuts(24, "24.mkv"), lambda: cuts(60, "60.mov"), lambda: cuts(25, "25.webm"), many, layers, sounds, ducks, lambda: together("mp4"), lambda: together("ts"), lambda: together("mkv"), hdr, words, odd_files, refused, joined]

    def attempt(t):
        try:
            t()
        except Exception as e:
            ok(getattr(t, "__name__", "?"), False, repr(e)[:1500])
    list(pool.map(attempt, tests))
print(f"{len(failed)} failed")
sys.exit(1 if failed else 0)
