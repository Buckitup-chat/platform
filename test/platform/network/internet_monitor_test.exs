defmodule PlatformTest.Network.InternetMonitorTest do
  use ExUnit.Case, async: false

  import Rewire

  alias Phoenix.PubSub
  alias Platform.ChatBridge.Worker

  @incoming_topic Application.compile_env!(:chat, :topic_to_platform)
  @outgoing_topic Application.compile_env!(:chat, :topic_from_platform)

  @check_after 30
  @retry_after [20, 40]
  @slow_retry_after 50
  @hosts [{1, 1, 1, 1}, {8, 8, 8, 8}, {9, 9, 9, 9}, {208, 67, 222, 222}]

  defmodule VintageNetMock do
    use Agent

    def start_link(_), do: Agent.start_link(fn -> {%{}, []} end, name: __MODULE__)

    def subscribe(property) do
      pid = self()
      Agent.update(__MODULE__, fn {values, subs} -> {values, [{property, pid} | subs]} end)
    end

    def get(property), do: Agent.get(__MODULE__, fn {values, _} -> values[property] end)

    def link(iface, up?) do
      property = ["interface", iface, "lower_up"]

      __MODULE__
      |> Agent.get_and_update(fn {values, subs} ->
        {{values[property], subs}, {Map.put(values, property, up?), subs}}
      end)
      |> then(fn {old, subs} ->
        # Rewire renames `VintageNet` in the monitor's pattern to this module
        for {^property, pid} <- subs, do: send(pid, {__MODULE__, property, old, up?, %{}})
      end)
    end
  end

  # Answers with the queued results, `{:error, :etimedout}` once they run out,
  # and tells the test about each ping. `:block` hangs the ping until killed.
  defmodule TCPPingMock do
    use Agent

    def start_link(test), do: Agent.start_link(fn -> {test, []} end, name: __MODULE__)

    def answer(results), do: Agent.update(__MODULE__, fn {test, _} -> {test, results} end)

    def ping(iface, host) do
      __MODULE__
      |> Agent.get_and_update(fn
        {test, [result | rest]} -> {{test, result}, {test, rest}}
        {test, []} -> {{test, {:error, :etimedout}}, {test, []}}
      end)
      |> then(fn
        {test, :block} ->
          send(test, {:blocked, self()})
          Process.sleep(:infinity)

        {test, result} ->
          send(test, {:ping, iface, host})
          result
      end)
    end
  end

  rewire(Platform.Network.InternetMonitor,
    VintageNet: VintageNetMock,
    TCPPing: TCPPingMock,
    as: RewiredMonitor
  )

  setup do
    start_supervised!(VintageNetMock)
    start_supervised!({TCPPingMock, self()})
    PubSub.subscribe(Chat.PubSub, @outgoing_topic)
  end

  test "link up: checks after a delay, the first host that answers means online" do
    start_monitor()
    assert_receive {:platform_response, {:internet, false}}

    TCPPingMock.answer([{:error, :etimedout}, :ok])
    VintageNetMock.link("eth0", true)

    refute_receive {:ping, _, _}, @check_after - 10
    assert_receive {:ping, "eth0", {{1, 1, 1, 1}, 443}}, 100
    assert_receive {:ping, "eth0", {{8, 8, 8, 8}, 443}}
    assert_receive {:platform_response, {:internet, true}}
    assert RewiredMonitor.online?()

    refute_receive {:ping, _, _}, 100
  end

  test "no host answers: retries with backoff, then rechecks slowly until one does" do
    fast_checks = length(@retry_after) + 1
    timeouts = List.duplicate({:error, :etimedout}, (fast_checks + 1) * length(@hosts))
    TCPPingMock.answer(timeouts ++ [:ok])
    VintageNetMock.link("eth0", true)
    start_monitor()
    assert_receive {:platform_response, {:internet, false}}

    for _check <- 1..(fast_checks + 1), do: assert_hosts_pinged()
    refute RewiredMonitor.online?()

    assert_receive {:ping, "eth0", {{1, 1, 1, 1}, 443}}, @slow_retry_after * 2
    assert_receive {:platform_response, {:internet, true}}
    refute_receive {:ping, _, _}, @slow_retry_after * 2
  end

  test "link down during the slow wait cancels it" do
    VintageNetMock.link("eth0", true)
    start_monitor(slow_retry_after: 300)
    for _check <- 1..(length(@retry_after) + 1), do: assert_hosts_pinged()

    VintageNetMock.link("eth0", false)

    refute_receive {:ping, _, _}, 400
    refute RewiredMonitor.online?()
  end

  test "link down kills a check that is already running" do
    TCPPingMock.answer([:block])
    VintageNetMock.link("eth0", true)
    monitor = start_monitor()
    assert_receive {:blocked, ping}, 200

    VintageNetMock.link("eth0", false)
    :sys.get_state(monitor)

    refute Process.alive?(ping)
    refute_receive {:platform_response, {:internet, true}}, 100
  end

  test "link down: offline at once, the pending check is cancelled" do
    VintageNetMock.link("eth0", true)
    TCPPingMock.answer([:ok])
    start_monitor()
    assert_receive {:platform_response, {:internet, true}}, 200
    assert_receive {:ping, "eth0", _}

    VintageNetMock.link("eth0", false)
    assert_receive {:platform_response, {:internet, false}}
    refute RewiredMonitor.online?()

    VintageNetMock.link("eth0", true)
    VintageNetMock.link("eth0", false)
    refute_receive {:ping, _, _}, @check_after * 2
  end

  test "wlan0 is never checked" do
    start_monitor()
    VintageNetMock.link("wlan0", true)

    refute_receive {:ping, _, _}, @check_after * 2
    refute RewiredMonitor.online?()
  end

  test "host answers each :internet_state request as online" do
    worker = start_supervised!({Worker, name: :internet_state_test_worker})
    send(worker, :init)
    :sys.get_state(worker)

    for _ <- 1..2 do
      PubSub.broadcast(Chat.PubSub, @incoming_topic, :internet_state)
      assert_receive {:platform_response, {:internet, true}}
    end
  end

  defp start_monitor(opts \\ []) do
    [check_after: @check_after, retry_after: @retry_after, slow_retry_after: @slow_retry_after]
    |> Keyword.merge(opts)
    |> then(&start_supervised!({RewiredMonitor, &1}))
  end

  defp assert_hosts_pinged do
    for host <- @hosts, do: assert_receive({:ping, "eth0", {^host, 443}}, 200)
  end
end
