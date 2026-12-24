<?php
function document(int $n): string {
    $parts = [];
    for ($i = 0; $i < $n; $i++) {
        $tags = sprintf('["t%d", "t%d", "t%d"]', $i % 7, $i % 11, $i % 13);
        $parts[] = sprintf('{"id": %d, "name": "user-%d", "active": %s, "score": %d.5, "tags": %s, "address": {"city": "c%d", "zip": "%d"}}',
            $i, $i, $i % 3 == 0 ? 'true' : 'false', $i * 7 % 1000, $tags, $i % 50, 10000 + $i);
    }
    return '[' . implode(', ', $parts) . ']';
}
function main(): void {
    $docs = [document(2000), document(2001)];
    $total = 0.0; $size = 0;
    for ($r = 0; $r < 100; $r++) {
        $v = json_decode($docs[$r % 2], true);
        foreach ($v as $rec) $total += $rec['score'];
        $size = strlen(json_encode($v));
    }
    printf("%d %.1f\n", $size, $total);
}
main();
