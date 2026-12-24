require "json"
run lambda { |env|
  case env["PATH_INFO"]
  when "/" then [200, { "content-type" => "text/plain; charset=utf-8" }, ["hello, world\n"]]
  when "/json" then [200, { "content-type" => "application/json" }, [JSON.generate({ message: "hello, world", id: 42, tags: %w[a b] })]]
  else [404, { "content-type" => "text/plain" }, ["not found\n"]]
  end
}
