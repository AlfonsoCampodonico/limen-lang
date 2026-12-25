// Primes up to 20 million: a list built with Add, then changed in place.
long n = 20_000_000;
var prime = new List<bool>();
for (long i = 0; i <= n; i++) prime.Add(true);
prime[0] = false;
prime[1] = false;
for (long p = 2; p * p <= n; p++)
{
    if (prime[(int)p])
    {
        for (long m = p * p; m <= n; m += p) prime[(int)m] = false;
    }
}
long count = 0;
foreach (bool b in prime)
{
    if (b) count++;
}
Console.WriteLine(count);
