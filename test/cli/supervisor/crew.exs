# What Elixir's DynamicSupervisor does with the scenarios of crew.txt: its
# output is crew-elixir.txt, which `limen test crew.lmn` holds std's
# `supervisor` to. After changing the scenarios:
#
#     cd test/cli/supervisor && elixir crew.exs > crew-elixir.txt
#
# A scenario: `S ID MAX_CHILDREN MAX_RESTARTS TOP`, a DynamicSupervisor that
# is the only child of a Supervisor with TOP restarts, and what happens, each
# once all is quiet: `x add NAME RESTART KIND`, `x del NAME`, `x names`,
# `x crash|err|ok NAME`. When told to stop, a `good` child does, a `bad` one
# crashes and a `stubborn` one hangs. A `noinit` child never starts, a
# `flaky` one only the first time. A `sup` is a Supervisor that may restart
# once, with the children NAME.1 and NAME.2.
#
# Its line: after `|` for each step, in the order of the alphabet, `+a` for a
# child that started, `!a` for one that could not, `-a` for one told to stop;
# then the answer. At the end whether the supervisor above gave up.
Logger.configure(level: :none)
defmodule C do
  use GenServer
  def via(log, name), do: {:via, Registry, {Names, {log, name}}}
  def start_link({log, name, _} = a), do: GenServer.start_link(__MODULE__, a, name: via(log, name))
  def init({log, name, kind}) do
    Process.flag(:trap_exit, true)
    again = not :ets.insert_new(:seen, {{log, name}})
    if kind == "noinit" or (kind == "flaky" and again) do
      send(log, {:l, "!" <> name})
      {:stop, :refused}
    else
      send(log, {:l, "+" <> name})
      {:ok, {log, name, kind}}
    end
  end
  def handle_info("crash", s), do: {:stop, :boom, s}
  def handle_info("err", s), do: {:stop, :err, s}
  def handle_info("ok", s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}
  def terminate(:shutdown, {log, name, kind}) do
    send(log, {:l, "-" <> name})
    if kind == "stubborn", do: Process.sleep(1_000_000)
    if kind == "bad", do: raise("bad")
  end
  def terminate(_, _), do: :ok
end
defmodule R do
  def restart("always"), do: :permanent
  def restart("failure"), do: :transient
  def restart(_), do: :temporary
  def spec(log, n, _, "sup") do
    kids = for i <- ["1", "2"], do: spec(log, n <> "." <> i, "always", "good")
    opts = [strategy: :one_for_one, max_restarts: 1, max_seconds: 60, name: C.via(log, n)]
    %{id: n, type: :supervisor, restart: :permanent, start: {Supervisor, :start_link, [kids, opts]}}
  end
  def spec(log, n, r, k), do: %{id: n, restart: restart(r), shutdown: 40, start: {C, :start_link, [{log, n, k}]}}
  def pid(log, n) do
    case Registry.lookup(Names, {log, n}) do
      [{p, _}] -> p
      _ -> nil
    end
  end
  def act(["add", n, r, k], log, crew) do
    if k == "flaky", do: :ets.delete(:seen, {log, n})
    case DynamicSupervisor.start_child(crew, spec(log, n, r, k)) do
      {:ok, _} -> "ok"
      {:error, :max_children} -> "full"
      {:error, {:already_started, _}} -> "taken"
      {:error, _} -> "notup"
    end
  end
  def act(["del", n], log, crew) do
    case pid(log, n) do
      nil -> "no"
      p -> if DynamicSupervisor.terminate_child(crew, p) == :ok, do: "yes", else: "no"
    end
  end
  def act(["names"], _, crew) do
    DynamicSupervisor.which_children(crew)
    |> Enum.flat_map(fn {_, p, _, _} -> for {_, n} <- Registry.keys(Names, p), do: n end)
    |> Enum.sort() |> Enum.join(",")
  catch
    # Limen's `names` of a crew that is gone has none
    :exit, _ -> ""
  end
  def act([a, n], log, _) do
    # a supervisor is not told how to end
    if String.contains?(n, ".") or pid(log, n <> ".1") == nil do
      if p = pid(log, n), do: send(p, a)
    end
    "."
  end
  def logger(acc) do
    receive do
      {:l, x} -> logger([x | acc])
      {:get, p} -> send(p, {:log, Enum.sort(acc)}); logger([])
    end
  end
  def heard(log) do
    send(log, {:get, self()})
    receive do {:log, l} -> l end
  end
  def play([head | steps]) do
    Process.flag(:trap_exit, true)
    ["S", id, children, restarts, top] = String.split(head)
    log = spawn_link(fn -> logger([]) end)
    crew = C.via(log, "crew")
    opts = [strategy: :one_for_one, name: crew, max_children: String.to_integer(children), max_restarts: String.to_integer(restarts), max_seconds: 60]
    {:ok, sup} = Supervisor.start_link([{DynamicSupervisor, opts}], strategy: :one_for_one, max_restarts: String.to_integer(top), max_seconds: 60)
    line = for s <- steps do
      got = try do act(tl(String.split(s)), log, crew) catch :exit, _ -> "down" end
      Process.sleep(300)
      ["|" | heard(log)] ++ [got]
    end
    up = Process.alive?(sup)
    if up, do: (try do Supervisor.stop(sup, :shutdown) catch _, _ -> :ok end)
    Enum.join(List.flatten([id, line, "|", heard(log), (if up, do: "ok", else: "gaveup")]), " ")
  end
end
:ets.new(:seen, [:public, :named_table, :set])
{:ok, _} = Registry.start_link(keys: :unique, name: Names)
File.read!("crew.txt") |> String.split("\n", trim: true)
|> Enum.chunk_while([], fn l, acc -> if String.starts_with?(l, "S ") and acc != [], do: {:cont, Enum.reverse(acc), [l]}, else: {:cont, [l | acc]} end, fn acc -> {:cont, Enum.reverse(acc), []} end)
|> Task.async_stream(&R.play/1, max_concurrency: 400, timeout: :infinity, ordered: true)
|> Enum.each(fn {:ok, l} -> IO.puts(l) end)
