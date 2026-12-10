defmodule PlatformTest.Network.InternetMonitorTest do
  use ExUnit.Case, async: false

  import Rewire

  alias Phoenix.PubSub
  alias Platform.ChatBridge.Worker
  alias Platform.Network.InternetMonitor

  @incoming_topic Application.compile_env!(:chat, :topic_to_platform)
  @outgoing_topic Application.compile_env!(:chat, :topic_from_platform)

  defmodule VintageNetMock do
    use Agent

    def start_link(_), do: Agent.start_link(fn -> {%{}, []} end, name: __MODULE__)

    def subscribe(property) do
      pid = self()
      Agent.update(__MODULE__, fn {values, subs} -> {values, [{property, pid} | subs]} end)
    end

    def get(property), do: Agent.get(__MODULE__, fn {values, _} -> values[property] end)

    def set(iface, connection) do
      property = ["interface", iface, "connection"]

      __MODULE__
      |> Agent.get_and_update(fn {values, subs} ->
        {{values[property], subs}, {Map.put(values, property, connection), subs}}
      end)
      |> then(fn {old, subs} ->
        for {^property, pid} <- subs, do: send(pid, {__MODULE__, property, old, connection, %{}})
      end)
    end
  end

  rewire(InternetMonitor, VintageNet: VintageNetMock, as: RewiredMonitor)

  setup do
    start_supervised!(VintageNetMock)
    PubSub.subscribe(Chat.PubSub, @outgoing_topic)
  end

  test "announces the state at start" do
    VintageNetMock.set("wlan0", :internet)
    start_supervised!(RewiredMonitor)

    assert_receive {:platform_response, {:internet, true}}
    refute_receive {:platform_response, {:internet, _}}
  end

  test "gaining the internet is announced once" do
    start_supervised!(RewiredMonitor)
    assert_receive {:platform_response, {:internet, false}}

    VintageNetMock.set("eth0", :lan)
    VintageNetMock.set("eth0", :internet)
    assert_receive {:platform_response, {:internet, true}}

    VintageNetMock.set("wlan0", :internet)
    refute_receive {:platform_response, {:internet, _}}
  end

  test "only losing the last interface with the internet is announced" do
    VintageNetMock.set("eth0", :internet)
    VintageNetMock.set("wlan0", :internet)
    start_supervised!(RewiredMonitor)
    assert_receive {:platform_response, {:internet, true}}

    VintageNetMock.set("eth0", :disconnected)
    refute_receive {:platform_response, {:internet, _}}
    assert RewiredMonitor.online?()

    VintageNetMock.set("wlan0", :lan)
    assert_receive {:platform_response, {:internet, false}}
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
end
