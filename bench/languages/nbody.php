<?php
final class Body { public function __construct(public float $x, public float $y, public float $z, public float $vx, public float $vy, public float $vz, public float $mass) {} }
const SOLAR = 4.0 * 3.141592653589793 * 3.141592653589793;
function body($x, $y, $z, $vx, $vy, $vz, $m): Body { $d = 365.24; return new Body($x, $y, $z, $vx * $d, $vy * $d, $vz * $d, $m * SOLAR); }
function advance(array $bs, float $dt): void {
    for ($i = 0; $i < 5; $i++) {
        $a = $bs[$i];
        for ($j = $i + 1; $j < 5; $j++) {
            $b = $bs[$j];
            $dx = $a->x - $b->x; $dy = $a->y - $b->y; $dz = $a->z - $b->z;
            $d2 = $dx * $dx + $dy * $dy + $dz * $dz;
            $mag = $dt / ($d2 * sqrt($d2));
            $mi = $a->mass * $mag; $mj = $b->mass * $mag;
            $a->vx -= $dx * $mj; $a->vy -= $dy * $mj; $a->vz -= $dz * $mj;
            $b->vx += $dx * $mi; $b->vy += $dy * $mi; $b->vz += $dz * $mi;
        }
    }
    foreach ($bs as $b) { $b->x += $dt * $b->vx; $b->y += $dt * $b->vy; $b->z += $dt * $b->vz; }
}
function energy(array $bs): float {
    $e = 0.0;
    for ($i = 0; $i < 5; $i++) {
        $b = $bs[$i];
        $e += 0.5 * $b->mass * ($b->vx * $b->vx + $b->vy * $b->vy + $b->vz * $b->vz);
        for ($j = $i + 1; $j < 5; $j++) {
            $c = $bs[$j];
            $dx = $b->x - $c->x; $dy = $b->y - $c->y; $dz = $b->z - $c->z;
            $e -= $b->mass * $c->mass / sqrt($dx * $dx + $dy * $dy + $dz * $dz);
        }
    }
    return $e;
}
function main(): void {
    $bs = [
        body(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0),
        body(4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01, 1.66007664274403694e-03, 7.69901118419740425e-03, -6.90460016972063023e-05, 9.54791938424326609e-04),
        body(8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01, -2.76742510726862411e-03, 4.99852801234917238e-03, 2.30417297573763929e-05, 2.85885980666130812e-04),
        body(1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01, 2.96460137564761618e-03, 2.37847173959480950e-03, -2.96589568540237556e-05, 4.36624404335156298e-05),
        body(1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01, 2.68067772490389322e-03, 1.62824170038242295e-03, -9.51592254519715870e-05, 5.15138902046611451e-05),
    ];
    $px = $py = $pz = 0.0;
    foreach ($bs as $b) { $px += $b->vx * $b->mass; $py += $b->vy * $b->mass; $pz += $b->vz * $b->mass; }
    $bs[0]->vx = 0.0 - $px / SOLAR; $bs[0]->vy = 0.0 - $py / SOLAR; $bs[0]->vz = 0.0 - $pz / SOLAR;
    printf("%.12g\n", energy($bs));
    for ($s = 0; $s < 2000000; $s++) advance($bs, 0.01);
    printf("%.12g\n", energy($bs));
}
main();
