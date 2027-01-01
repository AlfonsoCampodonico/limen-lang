"""Whether what the consumers handled (eat1 to eat3) is what the topic holds
(all), and the topic what was sent. Run by kafka.sh."""
import collections
import sys

read = lambda name: [line.split() for line in open("%s/%s" % (sys.argv[1], name))]
held = {(p, o): (k, int(v)) for p, o, k, v in read("all")}
keys = collections.defaultdict(list)
for at in sorted(held, key=lambda at: (int(at[0]), int(at[1]))):
    keys[held[at][0]].append(held[at][1])
wrong = [k for k, v in keys.items() if v != list(range(len(v)))]
handled = collections.Counter()
back = 0
for name in ("eat1", "eat2", "eat3"):
    last = {}
    for line in read(name):
        # the last line of a consumer that was killed may be cut short
        if len(line) != 4 or (line[0], line[1]) not in held:
            continue
        handled[(line[0], line[1])] += 1
        back += last.get(line[0], -1) >= int(line[1])
        last[line[0]] = int(line[1])
lost = len(held) - len(handled)
sent = int(read("sent")[-1][1])
print("%d sent, %d there, %d senders with gaps, doubles or disorder; %d not handled, %d handled twice, %d out of order"
      % (sent, len(held), len(wrong), lost, sum(handled.values()) - len(handled), back))
sys.exit(1 if wrong or lost or back or sent != len(held) or sent < 1000 else 0)
