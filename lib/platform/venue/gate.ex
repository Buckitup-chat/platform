defmodule Platform.Venue.Gate do
  @moduledoc """
  Which phones on the venue Wi-Fi may reach the internet, kept in iptables.

  A phone is open while its (ip, mac) pair has a RETURN rule in `VENUE_FWD`
  (filter, forwarding) and `VENUE_PRE` (nat). A closed phone's forwarded
  traffic is rejected at once, and its plain HTTP is redirected to the portal
  on port 80, which is how phones notice the portal. `VENUE_IN` limits what
  any phone may reach on the device itself: DHCP, DNS, the portal, HTTPS and
  the TURN relay.

  Pairs expire after the settings' `OPEN_MINUTES`; the set lives in memory,
  so a reboot closes every phone again, as captive-mvp's nft set does.
  """

  use GenServer
  use Toolbox.OriginLog

  @sweep_ms 60_000
  @mac_re ~r/^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name_opt(opts))
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  # `name: nil` starts an unnamed server (tests).
  defp name_opt(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> []
      name -> [name: name]
    end
  end

  @doc "Opens `{ip, mac}` (strings) for the configured time; true on success."
  def open(server \\ __MODULE__, ip, mac), do: GenServer.call(server, {:open, ip, mac})

  def open?(server \\ __MODULE__, ip, mac), do: GenServer.call(server, {:open?, ip, mac})

  @doc "The MAC of a phone on the Wi-Fi by its IP, from the ARP table."
  def mac_of(ip, opts \\ []) do
    wlan = Keyword.get_lazy(opts, :wlan, fn -> Platform.Venue.get(:wlan) end)
    arp = Keyword.get(opts, :arp, "/proc/net/arp")

    with {:ok, text} <- File.read(arp) do
      text
      |> String.split("\n", trim: true)
      |> Enum.drop(1)
      |> Enum.find_value(fn line ->
        # IP, HW type, Flags, HW address, Mask, Device; flags 0x0 = incomplete
        case String.split(line) do
          [^ip, _, flags, mac, _, ^wlan | _] when flags != "0x0" -> valid_mac(String.downcase(mac))
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end

  defp valid_mac("00:00:00:00:00:00"), do: nil
  defp valid_mac(mac), do: if(Regex.match?(@mac_re, mac), do: mac)

  @doc "iptables argument lists that build the chains; pure, for tests."
  def setup_commands(ap) do
    chains = [{"filter", "VENUE_IN"}, {"filter", "VENUE_FWD"}, {"nat", "VENUE_PRE"}]

    Enum.flat_map(chains, fn {t, c} -> [["-t", t, "-N", c], ["-t", t, "-F", c]] end) ++
      [
        ~w[-t filter -A VENUE_IN -m state --state ESTABLISHED,RELATED -j ACCEPT],
        ~w[-t filter -A VENUE_IN -p icmp -j ACCEPT],
        ~w[-t filter -A VENUE_IN -p udp -m multiport --dports 53,67,3478 -j ACCEPT],
        ~w[-t filter -A VENUE_IN -p udp --dport 49152:50175 -j ACCEPT],
        ~w[-t filter -A VENUE_IN -p tcp -m multiport --dports 53,80,443,3478 -j ACCEPT],
        ~w[-t filter -A VENUE_IN -j DROP],
        ~w[-t filter -A VENUE_FWD -p tcp -j REJECT --reject-with tcp-reset],
        ~w[-t filter -A VENUE_FWD -j REJECT --reject-with icmp-admin-prohibited],
        ["-t", "nat", "-A", "VENUE_PRE", "-d", ap, "-j", "RETURN"],
        ~w[-t nat -A VENUE_PRE -p tcp --dport 80 -j REDIRECT --to-ports 80]
      ]
  end

  @doc "The jumps into the chains: `{check, insert}` argument lists."
  def jump_commands(wlan) do
    for {t, from, to} <- [
          {"filter", "INPUT", "VENUE_IN"},
          {"filter", "FORWARD", "VENUE_FWD"},
          {"nat", "PREROUTING", "VENUE_PRE"}
        ] do
      {["-t", t, "-C", from, "-i", wlan, "-j", to], ["-t", t, "-I", from, "1", "-i", wlan, "-j", to]}
    end
  end

  @doc "Rules that open one pair; `op` is \"-I\" (with position) or \"-D\"."
  def client_commands(op, ip, mac) do
    pos = if op == "-I", do: ["1"], else: []
    match = ["-s", ip, "-m", "mac", "--mac-source", mac, "-j", "RETURN"]
    [["-t", "filter", op, "VENUE_FWD"] ++ pos ++ match, ["-t", "nat", op, "VENUE_PRE"] ++ pos ++ match]
  end

  @impl true
  def init(opts) do
    state = %{
      open: %{},
      iptables: Keyword.get(opts, :iptables, &run_iptables/1),
      wlan: Keyword.get_lazy(opts, :wlan, fn -> Platform.Venue.get(:wlan) end),
      ap: Keyword.get_lazy(opts, :ap, &Platform.Venue.ap_address/0),
      minutes: Keyword.get(opts, :open_minutes),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    }

    ensure_chains(state)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:open?, ip, mac}, _from, state) do
    {:reply, Map.has_key?(state.open, {ip, mac}), state}
  end

  def handle_call({:open, ip, mac}, _from, state) do
    key = {ip, mac}
    deadline = state.now.() + open_ms(state)

    if Map.has_key?(state.open, key) do
      {:reply, true, put_in(state.open[key], deadline)}
    else
      ok? = client_commands("-I", ip, mac) |> Enum.map(state.iptables) |> Enum.all?(&(&1 == 0))

      if ok? do
        {:reply, true, put_in(state.open[key], deadline)}
      else
        Enum.each(client_commands("-D", ip, mac), state.iptables)
        log(["could not open ", ip], :warning)
        {:reply, false, state}
      end
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    now = state.now.()
    {expired, kept} = Map.split_with(state.open, fn {_, deadline} -> deadline <= now end)
    Enum.each(expired, fn {{ip, mac}, _} -> Enum.each(client_commands("-D", ip, mac), state.iptables) end)
    state = %{state | open: kept}
    ensure_chains(state)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  @chains [{"filter", "VENUE_IN"}, {"filter", "VENUE_FWD"}, {"nat", "VENUE_PRE"}]

  # Builds the chains when any is missing (first start, or a setup that lost a
  # race for the xtables lock), puts the open phones back, then the jumps.
  defp ensure_chains(state) do
    if Enum.any?(@chains, fn {t, c} -> state.iptables.(["-t", t, "-S", c]) != 0 end) do
      Enum.each(setup_commands(state.ap), state.iptables)
      Enum.each(Map.keys(state.open), fn {ip, mac} -> Enum.each(client_commands("-I", ip, mac), state.iptables) end)
    end

    ensure_jumps(state)
  end

  defp ensure_jumps(state) do
    for {check, insert} <- jump_commands(state.wlan), state.iptables.(check) != 0 do
      state.iptables.(insert)
    end
  end

  defp open_ms(%{minutes: m}) when is_integer(m), do: m * 60_000

  defp open_ms(_) do
    case Integer.parse(Platform.Venue.Settings.get("OPEN_MINUTES")) do
      {m, _} when m > 0 -> m * 60_000
      _ -> 180 * 60_000
    end
  end

  # -w: wait for the xtables lock; the platform sets its own rules at the same time.
  defp run_iptables(args) do
    {out, code} = System.cmd("iptables", ["-w", "10" | args], stderr_to_stdout: true)

    if code != 0 and not quiet_failure?(args, out),
      do: log(["iptables ", Enum.join(args, " "), ": ", out], :warning)

    code
  end

  # -C and -S answer "no" by failing; -N fails on a chain that already exists.
  defp quiet_failure?(args, out),
    do: "-C" in args or "-S" in args or ("-N" in args and out =~ "already exists")
end
