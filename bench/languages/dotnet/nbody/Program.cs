// The classic n-body simulation over an array of structs, updated in place.
Body[] bs =
[
    Body.New(0, 0, 0, 0, 0, 0, 1),
    Body.New(4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01, 1.66007664274403694e-03, 7.69901118419740425e-03, -6.90460016972063023e-05, 9.54791938424326609e-04),
    Body.New(8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01, -2.76742510726862411e-03, 4.99852801234917238e-03, 2.30417297573763929e-05, 2.85885980666130812e-04),
    Body.New(1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01, 2.96460137564761618e-03, 2.37847173959480950e-03, -2.96589568540237556e-05, 4.36624404335156298e-05),
    Body.New(1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01, 2.68067772490389322e-03, 1.62824170038242295e-03, -9.51592254519715870e-05, 5.15138902046611451e-05),
];
double px = 0, py = 0, pz = 0;
foreach (var b in bs)
{
    px += b.Vx * b.Mass;
    py += b.Vy * b.Mass;
    pz += b.Vz * b.Mass;
}
bs[0].Vx = 0 - px / Body.Solar;
bs[0].Vy = 0 - py / Body.Solar;
bs[0].Vz = 0 - pz / Body.Solar;
Console.WriteLine(Energy(bs));
for (int step = 0; step < 2_000_000; step++) Advance(bs, 0.01);
Console.WriteLine(Energy(bs));

static void Advance(Body[] bs, double dt)
{
    for (int i = 0; i < bs.Length; i++)
    {
        ref Body a = ref bs[i];
        for (int j = i + 1; j < bs.Length; j++)
        {
            ref Body b = ref bs[j];
            double dx = a.X - b.X, dy = a.Y - b.Y, dz = a.Z - b.Z;
            double d2 = dx * dx + dy * dy + dz * dz;
            double mag = dt / (d2 * Math.Sqrt(d2));
            double mi = a.Mass * mag, mj = b.Mass * mag;
            a.Vx -= dx * mj;
            a.Vy -= dy * mj;
            a.Vz -= dz * mj;
            b.Vx += dx * mi;
            b.Vy += dy * mi;
            b.Vz += dz * mi;
        }
    }
    for (int i = 0; i < bs.Length; i++)
    {
        ref Body b = ref bs[i];
        b.X += dt * b.Vx;
        b.Y += dt * b.Vy;
        b.Z += dt * b.Vz;
    }
}

static double Energy(Body[] bs)
{
    double e = 0;
    for (int i = 0; i < bs.Length; i++)
    {
        Body b = bs[i];
        e += 0.5 * b.Mass * (b.Vx * b.Vx + b.Vy * b.Vy + b.Vz * b.Vz);
        for (int j = i + 1; j < bs.Length; j++)
        {
            double dx = b.X - bs[j].X, dy = b.Y - bs[j].Y, dz = b.Z - bs[j].Z;
            e -= b.Mass * bs[j].Mass / Math.Sqrt(dx * dx + dy * dy + dz * dz);
        }
    }
    return e;
}

struct Body
{
    public const double Solar = 4.0 * 3.141592653589793 * 3.141592653589793;
    public double X, Y, Z, Vx, Vy, Vz, Mass;

    public static Body New(double x, double y, double z, double vx, double vy, double vz, double mass) =>
        new() { X = x, Y = y, Z = z, Vx = vx * 365.24, Vy = vy * 365.24, Vz = vz * 365.24, Mass = mass * Solar };
}
