require 'json'
def document(n)
  "[" + (0...n).map { |i|
    tags = %(["t#{i % 7}", "t#{i % 11}", "t#{i % 13}"])
    %({"id": #{i}, "name": "user-#{i}", "active": #{i % 3 == 0}, "score": #{i * 7 % 1000}.5, "tags": #{tags}, "address": {"city": "c#{i % 50}", "zip": "#{10000 + i}"}})
  }.join(", ") + "]"
end
docs = [document(2000), document(2001)]
total = 0.0
size = 0
100.times do |r|
  v = JSON.parse(docs[r % 2])
  v.each { |rec| total += rec["score"] }
  size = JSON.generate(v).bytesize
end
puts "#{size} #{total}"
