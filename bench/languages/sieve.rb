def main
  n = 20_000_000
  a = []
  i = 0
  while i <= n
    a << true
    i += 1
  end
  a[0] = a[1] = false
  i = 2
  while i * i <= n
    if a[i]
      m = i * i
      while m <= n
        a[m] = false
        m += i
      end
    end
    i += 1
  end
  puts a.count(true)
end
main
