defmodule Platform.Network.InternetMonitor do
  @moduledoc """
  Tells Chat whether the device has the internet.

  Online means that eth0 or wlan0 has the VintageNet connection `:internet`.
  That is checked, not read from the link: `VintageNet.Connectivity.InternetChecker`
  opens a TCP connection through the interface to one of the `:internet_host_list`
  hosts (`config/platform/target.exs`), unless the app's own connections already
  carry traffic beyond the LAN. It repeats this every 30 s. Three failures in a
  row turn `:internet` into `:lan`, a link going down does it at once.

  The state is broadcast as `{:platform_response, {:internet, online?}}` at
  start and on each change. Nothing is debounced here: Chat does that. When
  Chat asks (`:internet_state`), `Platform.ChatBridge.Worker` answers with
  `online?/0`.
  """

  use GenServer
  use Toolbox.OriginLog

  alias Platform.ChatBridge

  @ifaces ["eth0", "wlan0"]

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  def online?, do: Enum.any?(@ifaces, &(connection(&1) == :internet))

  @impl true
  def init(_) do
    Enum.each(@ifaces, &VintageNet.subscribe(["interface", &1, "connection"]))

    {:ok, %{online: nil}, {:continue, :announce}}
  end

  @impl true
  def handle_continue(:announce, state), do: {:noreply, announce_change(state)}

  # The event only says that something changed: the state is read anew, so a
  # queued stale event never overrides a newer answer of `online?/0`
  @impl true
  def handle_info({VintageNet, ["interface", _iface, "connection"], _old, _new, _meta}, state) do
    {:noreply, announce_change(state)}
  end

  defp announce_change(%{online: known} = state) do
    case online?() do
      ^known ->
        state

      online ->
        log(["internet: ", inspect(online)], :info)
        ChatBridge.notify({:internet, online})
        %{state | online: online}
    end
  end

  defp connection(iface), do: VintageNet.get(["interface", iface, "connection"])
end
