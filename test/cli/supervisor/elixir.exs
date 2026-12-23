# What Elixir's Supervisor does with the scenarios of scenarios.txt: its
# output is elixir.txt, which `limen test elixir.lmn` holds std's
# `supervisor` to. After changing the scenarios:
#
#     cd test/cli/supervisor && elixir elixir.exs > elixir.txt
#
# A scenario: `S ID`, a supervisor (`sup STRATEGY MAX_RESTARTS NAME`), its
# children up to `end` (supervisors, or `c NAME RESTART KIND`), and what
# happens to them, each once all is quiet (`x NAME crash|err|ok`). When told
# to stop, a `good` child does, a `bad` one crashes and a `stubborn` one hangs.
#
# Its line: `+c0` for a child that started, `-c0` for one told to stop, `|`
# before each happening, and at the end whether the supervisor gave up.
Logger.configure(level: :none)
defmodule C do
  use GenServer
  def start_link(a), do: GenServer.start_link(__MODULE__, a)
  def init({log,name,kind}) do
    Process.flag(:trap_exit, true)
    send(log, {:l, "+"<>name}); :ets.insert(:reg, {{log,name}, self()})
    {:ok, {log,name,kind}}
  end
  def handle_info("crash", s), do: {:stop, :boom, s}
  def handle_info("err", s), do: {:stop, :err, s}
  def handle_info("ok", s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}
  def terminate(:shutdown, {log,name,kind}) do
    send(log, {:l, "-"<>name})
    if kind == "stubborn", do: Process.sleep(1000000)
    if kind == "bad", do: raise "bad"
  end
  def terminate(_, _), do: :ok
end
defmodule R do
  def strat("one"), do: :one_for_one
  def strat("all"), do: :one_for_all
  def strat(_), do: :rest_for_one
  def kids(["end"|t], acc), do: {Enum.reverse(acc), t}
  def kids([h|t], acc) do
    case String.split(h) do
      ["c",n,r,k] -> kids(t, [{:c,n,r,k}|acc])
      ["sup",s,m,n] -> {ks,t2} = kids(t, []); kids(t2, [{:s,n,s,String.to_integer(m),ks}|acc])
    end
  end
  def spec({:c,n,r,k}, log), do: %{id: n, start: {C,:start_link,[{log,n,k}]}, shutdown: 40, restart: case r do "always"->:permanent; "failure"->:transient; _->:temporary end}
  def spec({:s,n,s,m,ks}, log), do: %{id: n, type: :supervisor, start: {Supervisor,:start_link,[Enum.map(ks,&spec(&1,log)),[strategy: strat(s),max_restarts: m,max_seconds: 60]]}}
  def scen([]), do: []
  def scen(["S "<>id, sup|t]) do
    ["sup",s,m,_]=String.split(sup); {ks,t}=kids(t,[])
    {st,t}=Enum.split_while(t,&String.starts_with?(&1,"x "))
    [{id,s,String.to_integer(m),ks,Enum.map(st,&tl(String.split(&1)))}|scen(t)]
  end
  def logger(acc) do
    receive do {:l,x}->logger([x|acc]); {:get,p}->send(p,{:log,Enum.reverse(acc)}) end
  end
  def play({id,s,m,ks,st}) do
    Process.flag(:trap_exit,true)
    log=spawn_link(fn->logger([]) end)
    {:ok,sup}=Supervisor.start_link(Enum.map(ks,&spec(&1,log)),strategy: strat(s),max_restarts: m,max_seconds: 60)
    Process.sleep(300)
    for [n,a] <- st do
      send(log,{:l,"|"})
      case :ets.lookup(:reg,{log,n}) do [{_,p}]->send(p,a); _->:ok end
      Process.sleep(300)
    end
    up=Process.alive?(sup)
    if up, do: (try do Supervisor.stop(sup,:shutdown) catch _,_->:ok end)
    send(log,{:get,self()})
    l=receive do {:log,l}->l end
    Enum.join([id|l]," ")<>(if up, do: " ok", else: " gaveup")
  end
end
:ets.new(:reg,[:public,:named_table,:set])
R.scen(File.read!("scenarios.txt")|>String.split("\n",trim: true))
|> Task.async_stream(&R.play/1,max_concurrency: 600,timeout: :infinity,ordered: true)
|> Enum.each(fn {:ok,l}->IO.puts(l) end)
