<?php
function main(): void {
    ini_set('memory_limit', -1);
    $n = 20000000;
    $p = [];
    for ($i = 0; $i <= $n; $i++) $p[] = true;
    $p[0] = $p[1] = false;
    for ($i = 2; $i * $i <= $n; $i++)
        if ($p[$i]) for ($m = $i * $i; $m <= $n; $m += $i) $p[$m] = false;
    $c = 0;
    foreach ($p as $b) if ($b) $c++;
    echo $c, "\n";
}
main();
