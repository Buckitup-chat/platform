defmodule Platform.Network.InternetMonitor do
  @moduledoc """
  Tells Chat whether the device has the internet.

  Checked once per link, on `eth0` only (`wlan0` is our access point, without
  a gateway). When eth0's `lower_up` becomes true, the monitor waits
  `check_after` ms (15 s) for DHCP, then tries the public hosts in turn with
  `VintageNet.Connectivity.TCPPing`. The first host that answers or refuses
  means online. When none does, it tries again after each of `retry_after`
  (10, 20, 40 and 80 s), then every `slow_retry_after` (15 min) until a host
  answers: after a power outage the router's WAN can take longer than the
  fast retries. Once online nothing is checked while the link stays up. eth0
  going down means offline at once and cancels a pending or running check;
  the next link up starts again from `check_after`.

  If the router loses its uplink while the cable stays plugged in, the device
  stays online until the link drops: online only means that Chat may try.

  VintageNet's own `connection` is not used: its `InternetChecker` probes every
  30 s, which is too much.

  The state is broadcast as `{:platform_response, {:internet, online?}}` at
  start and on each change. Nothing is debounced here: Chat does that. When
  Chat asks (`:internet_state`), `Platform.ChatBridge.Worker` answers with
  `online?/0`.
  """

  use GenServer
  use Toolbox.OriginLog

  alias Platform.ChatBridge
  alias VintageNet.Connectivity.TCPPing

  @iface "eth0"
  @lower_up ["interface", @iface, "lower_up"]

  @defaults [
    check_after: :timer.seconds(15),
    retry_after: [:timer.seconds(10), :timer.seconds(20), :timer.seconds(40), :timer.seconds(80)],
    slow_retry_after: :timer.minutes(15),
    hosts: [
      # Cloudflare
      {{1, 1, 1, 1}, 443},
      # Google
      {{8, 8, 8, 8}, 443},
      # Quad9
      {{9, 9, 9, 9}, 443},
      # OpenDNS
      {{208, 67, 222, 222}, 443}
    ]
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def online?(server \\ __MODULE__), do: GenServer.call(server, :online?)

  @impl true
  def init(opts) do
    opts =
      @defaults
      |> Keyword.merge(Application.get_env(:platform, __MODULE__, []))
      |> Keyword.merge(opts)
      |> Map.new()

    VintageNet.subscribe(@lower_up)
    state = %{opts: opts, online: false, timer: nil, check: nil, retries: opts.retry_after}

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    ChatBridge.notify({:internet, false})

    state
    |> link_changed(VintageNet.get(@lower_up) == true)
    |> noreply()
  end

  @impl true
  def handle_call(:online?, _from, state), do: {:reply, state.online, state}

  @impl true
  def handle_info(message, state) do
    case message do
      {VintageNet, @lower_up, _old, up?, _meta} ->
        state |> link_changed(up? == true) |> noreply()

      {:check, ref} when ref == state.timer ->
        state |> start_check() |> noreply()

      {ref, online?} when is_struct(state.check, Task) and ref == state.check.ref ->
        Process.demonitor(ref, [:flush])
        %{state | check: nil} |> checked(online?) |> noreply()

      _ ->
        noreply(state)
    end
  end

  # A repeated `lower_up` true while a check is pending or done changes nothing
  defp link_changed(state, up?) do
    cond do
      up? and is_nil(state.timer) and is_nil(state.check) and not state.online ->
        state |> schedule_check(state.opts.check_after)

      up? ->
        state

      true ->
        state |> cancel() |> set_online(false)
    end
  end

  defp schedule_check(state, delay) do
    ref = make_ref()
    Process.send_after(self(), {:check, ref}, delay)

    %{state | timer: ref}
  end

  defp start_check(state) do
    hosts = state.opts.hosts
    check = Task.async(fn -> Enum.any?(hosts, &(TCPPing.ping(@iface, &1) == :ok)) end)

    %{state | timer: nil, check: check}
  end

  # `retries` is the fast backoff left, then `:slow` for the periodic rechecks
  defp checked(state, online?) do
    case {online?, state.retries} do
      {true, _} ->
        state |> set_online(true)

      {false, [delay | rest]} ->
        %{state | retries: rest} |> schedule_check(delay)

      {false, []} ->
        log(["no internet on ", @iface, ", checking again every ", slow_minutes(state)], :info)
        %{state | retries: :slow} |> schedule_check(state.opts.slow_retry_after)

      {false, :slow} ->
        state |> schedule_check(state.opts.slow_retry_after)
    end
  end

  defp slow_minutes(state),
    do: [state.opts.slow_retry_after |> div(60_000) |> to_string(), " min"]

  # A stale `{:check, ref}` still in the mailbox no longer matches `timer`
  defp cancel(state) do
    if state.check, do: Task.shutdown(state.check, :brutal_kill)

    %{state | timer: nil, check: nil, retries: state.opts.retry_after}
  end

  defp set_online(state, online) do
    if online != state.online do
      log(["internet: ", inspect(online)], :info)
      ChatBridge.notify({:internet, online})
    end

    %{state | online: online}
  end

  defp noreply(state), do: {:noreply, state}
end
