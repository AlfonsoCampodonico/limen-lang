# Build JSON documents of 2,000 and 2,001 records, then parse it and write it back
# out 100 times. Prints the document's length and a checksum of the scores.
import json


def document(n):
    parts = []
    for i in range(n):
        tags = f'["t{i % 7}", "t{i % 11}", "t{i % 13}"]'
        active = "true" if i % 3 == 0 else "false"
        parts.append(
            f'{{"id": {i}, "name": "user-{i}", "active": {active}, "score": {i * 7 % 1000}.5, '
            f'"tags": {tags}, "address": {{"city": "c{i % 50}", "zip": "{10000 + i}"}}}}'
        )
    return "[" + ", ".join(parts) + "]"


def main():
    docs = [document(2000), document(2001)]
    total = 0.0
    size = 0
    for r in range(100):
        v = json.loads(docs[r % 2])
        for rec in v:
            total += rec["score"]
        size = len(json.dumps(v, separators=(",", ":")))
    print(size, total)


main()
