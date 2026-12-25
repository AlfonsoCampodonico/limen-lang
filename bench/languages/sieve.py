# Primes up to 20 million: a list built with append, then changed in place.
def main():
    n = 20_000_000
    a = []
    i = 0
    while i <= n:
        a.append(True)
        i += 1
    a[0] = a[1] = False
    i = 2
    while i * i <= n:
        if a[i]:
            m = i * i
            while m <= n:
                a[m] = False
                m += i
        i += 1
    print(a.count(True))


main()
