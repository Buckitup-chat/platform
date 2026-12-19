defmodule Platform.VenueTest do
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias Platform.Venue.AdminAuth
  alias Platform.Venue.FrontDoor
  alias Platform.Venue.Gate
  alias Platform.Venue.Portal
  alias Platform.Venue.Settings

  describe "Settings.parse/1" do
    test "reads config.env lines the way captive-mvp's portal does" do
      text = """
      # comment
      SSID="caffe wifi"
      COUNTRY=LV   # trailing comment
      EMPTY=
      QUOTE='it''s'
      HASH="a #b"
      no equals sign
      """

      assert Settings.parse(text) == %{
               "SSID" => "caffe wifi",
               "COUNTRY" => "LV",
               "EMPTY" => "",
               "QUOTE" => "it''s",
               "HASH" => "a #b"
             }
    end
  end

  describe "Gate" do
    setup do
      {:ok, calls} = Agent.start_link(fn -> [] end)

      # Chains exist once created (-N) and vanish on flush_all (a lost setup);
      # -C answers "missing" so the jumps get inserted.
      iptables = fn args ->
        Agent.update(calls, &[args | &1])

        cond do
          "-C" in args -> 1
          "-S" in args -> if :persistent_term.get({__MODULE__, :chains}, false), do: 0, else: 1
          "-N" in args -> :persistent_term.put({__MODULE__, :chains}, true) && 0
          true -> 0
        end
      end

      :persistent_term.put({__MODULE__, :chains}, false)

      :persistent_term.put({__MODULE__, :now}, 0)
      now = fn -> :persistent_term.get({__MODULE__, :now}) end

      {:ok, gate} =
        Gate.start_link(
          name: nil,
          iptables: iptables,
          wlan: "wlan0",
          ap: "192.168.50.1",
          open_minutes: 1,
          now: now
        )

      %{gate: gate, calls: fn -> calls |> Agent.get(& &1) |> Enum.reverse() end}
    end

    test "builds the chains and jumps on start", %{calls: calls} do
      all = calls.()
      assert ["-t", "nat", "-A", "VENUE_PRE", "-d", "192.168.50.1", "-j", "RETURN"] in all
      assert ["-t", "filter", "-I", "FORWARD", "1", "-i", "wlan0", "-j", "VENUE_FWD"] in all
      assert ["-t", "nat", "-I", "PREROUTING", "1", "-i", "wlan0", "-j", "VENUE_PRE"] in all
      assert ["-t", "filter", "-I", "INPUT", "1", "-i", "wlan0", "-j", "VENUE_IN"] in all
      # the closed default comes last in each chain
      fwd = Enum.filter(all, &match?(["-t", "filter", "-A", "VENUE_FWD" | _], &1))
      assert List.last(fwd) == ~w[-t filter -A VENUE_FWD -j REJECT --reject-with icmp-admin-prohibited]
    end

    test "opens a pair, then closes it after the open time", %{gate: gate, calls: calls} do
      ip = "192.168.50.23"
      mac = "aa:bb:cc:dd:ee:ff"
      refute Gate.open?(gate, ip, mac)
      assert Gate.open(gate, ip, mac)
      assert Gate.open?(gate, ip, mac)

      match = ["-s", ip, "-m", "mac", "--mac-source", mac, "-j", "RETURN"]
      assert (["-t", "filter", "-I", "VENUE_FWD", "1"] ++ match) in calls.()
      assert (["-t", "nat", "-I", "VENUE_PRE", "1"] ++ match) in calls.()

      :persistent_term.put({__MODULE__, :now}, 61_000)
      send(gate, :sweep)
      refute Gate.open?(gate, ip, mac)
      assert (["-t", "filter", "-D", "VENUE_FWD"] ++ match) in calls.()
      assert (["-t", "nat", "-D", "VENUE_PRE"] ++ match) in calls.()
    end

    test "rebuilds missing chains on the next sweep and keeps open phones", %{gate: gate, calls: calls} do
      assert Gate.open(gate, "192.168.50.23", "aa:bb:cc:dd:ee:ff")
      setups_before = Enum.count(calls.(), &match?(["-t", "nat", "-N", "VENUE_PRE"], &1))

      # chains lost (e.g. setup raced the platform's own iptables calls)
      :persistent_term.put({__MODULE__, :chains}, false)
      send(gate, :sweep)
      assert Gate.open?(gate, "192.168.50.23", "aa:bb:cc:dd:ee:ff")

      all = calls.()
      assert Enum.count(all, &match?(["-t", "nat", "-N", "VENUE_PRE"], &1)) == setups_before + 1
      reopen = ["-t", "filter", "-I", "VENUE_FWD", "1", "-s", "192.168.50.23", "-m", "mac", "--mac-source", "aa:bb:cc:dd:ee:ff", "-j", "RETURN"]
      assert Enum.count(all, &(&1 == reopen)) == 2
    end

    test "mac_of reads complete entries on the Wi-Fi only" do
      arp = Path.join(System.tmp_dir!(), "arp-#{System.unique_integer([:positive])}")

      File.write!(arp, """
      IP address       HW type     Flags       HW address            Mask     Device
      192.168.50.23    0x1         0x2         AA:BB:CC:DD:EE:FF     *        wlan0
      192.168.50.24    0x1         0x0         00:00:00:00:00:00     *        wlan0
      192.168.1.5      0x1         0x2         11:22:33:44:55:66     *        eth0
      """)

      assert Gate.mac_of("192.168.50.23", arp: arp, wlan: "wlan0") == "aa:bb:cc:dd:ee:ff"
      assert Gate.mac_of("192.168.50.24", arp: arp, wlan: "wlan0") == nil
      assert Gate.mac_of("192.168.1.5", arp: arp, wlan: "wlan0") == nil
      assert Gate.mac_of("192.168.50.99", arp: arp, wlan: "wlan0") == nil
    end
  end

  describe "FrontDoor.route/1" do
    test "lets through what the web app and the old interface use" do
      for path <- [
            "/app/",
            "/app/assets/index.js",
            "/walc-external-bundle.js",
            "/electric/v1/shapes",
            "/webrtc-socket/websocket",
            "/trusted",
            "/trusted/chats",
            "/live/websocket",
            "/assets/app.js",
            "/get/file/abc",
            "/upload_chunk/k"
          ] do
        assert FrontDoor.route(split(path)) == :pass, path
      end
    end

    test "asks the owner for the table views, including disguised paths" do
      for path <- ["/electric", "/electric/user_cards", "/%65lectric/user_cards", "//electric"] do
        assert FrontDoor.route(split(path)) == :owner, path
      end
    end

    test "closes the rest of the endpoint" do
      for path <- ["/reset", "/db_log", "/log", "/get/backup/x", "/storage-api/dump", "/naive_api", "/application"] do
        assert FrontDoor.route(split(path)) == :closed, path
      end

      assert FrontDoor.route([]) == :root
    end

    defp split(path), do: String.split(path, "/", trim: true)
  end

  describe "FrontDoor.call/2" do
    defmodule Endpoint do
      def init(opts), do: opts
      def call(conn, _), do: send_resp(conn, 200, "chat")
    end

    setup do
      file = Path.join(System.tmp_dir!(), "pw-#{System.unique_integer([:positive])}")
      File.write!(file, hash("secret"))
      %{opts: [endpoint: Endpoint, password_file: file]}
    end

    test "passes the app, closes the rest", %{opts: opts} do
      assert conn(:get, "/app/") |> FrontDoor.call(opts) |> Map.get(:resp_body) == "chat"
      assert conn(:get, "/reset") |> FrontDoor.call(opts) |> Map.get(:status) == 404
      assert conn(:get, "/") |> FrontDoor.call(opts) |> get_resp_header("location") == ["/app/"]
    end

    test "the table views need owner and the right password", %{opts: opts} do
      assert conn(:get, "/electric") |> FrontDoor.call(opts) |> Map.get(:status) == 401

      bad = conn(:get, "/electric") |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("owner", "nope"))
      assert FrontDoor.call(bad, opts).status == 401

      other = conn(:get, "/electric") |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("admin", "secret"))
      assert FrontDoor.call(other, opts).status == 401

      good = conn(:get, "/electric") |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("owner", "secret"))
      assert FrontDoor.call(good, opts).resp_body == "chat"
    end

    test "without a password file the table views stay closed" do
      opts = [endpoint: Endpoint, password_file: "/nonexistent/admin_password"]
      good = conn(:get, "/electric") |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("owner", "secret"))
      assert FrontDoor.call(good, opts).status == 401
    end
  end

  describe "AdminAuth.verify/2" do
    test "accepts the hash format prepare-secrets.sh writes" do
      line = hash("pässword") |> String.trim()
      assert AdminAuth.verify("pässword", line)
      refute AdminAuth.verify("password", line)
      refute AdminAuth.verify("pässword", "pbkdf2_sha256$10$AAAA$AAAA")
      refute AdminAuth.verify("pässword", "garbage")
    end
  end

  describe "Portal" do
    setup do
      {:ok, state} = Agent.start_link(fn -> %{open: MapSet.new()} end)

      opts = [
        ap: "192.168.50.1",
        domain: "Chat.Example",
        text: fn key -> Map.get(Settings.load("/nonexistent"), key, "") end,
        mac_of: fn "192.168.50.23" -> "aa:bb:cc:dd:ee:ff"; _ -> nil end,
        open?: fn ip, mac -> Agent.get(state, &MapSet.member?(&1.open, {ip, mac})) end,
        open: fn ip, mac -> Agent.update(state, &%{&1 | open: MapSet.put(&1.open, {ip, mac})}) || true end,
        tls_ready?: fn -> true end,
        local: fn _conn -> nil end
      ]

      %{opts: opts, state: state}
    end

    defp req(path, opts, host \\ "192.168.50.1", ip \\ {192, 168, 50, 23}) do
      conn(:get, path) |> Map.put(:host, host) |> Map.put(:remote_ip, ip) |> Portal.call(opts)
    end

    test "a closed phone sees Connect; Connect opens it; then BuckitUp", %{opts: opts, state: state} do
      page = req("/", opts)
      assert page.status == 200
      assert page.resp_body =~ ~s(href="/connect")

      connect = req("/connect", opts)
      assert get_resp_header(connect, "location") == ["/online"]
      assert Agent.get(state, &MapSet.member?(&1.open, {"192.168.50.23", "aa:bb:cc:dd:ee:ff"}))

      online = req("/online", opts)
      assert online.resp_body =~ "https://chat.example/app/"
      assert get_resp_header(req("/", opts), "location") == ["/online"]
    end

    test "no BuckitUp link while there is no certificate", %{opts: opts} do
      opts = Keyword.put(opts, :tls_ready?, fn -> false end)
      req("/connect", opts)
      refute req("/online", opts).resp_body =~ "/app/"
    end

    test "probes and foreign hosts go to the portal; the domain goes to HTTPS", %{opts: opts} do
      assert get_resp_header(req("/generate_204", opts, "connectivitycheck.gstatic.com"), "location") ==
               ["http://192.168.50.1/"]

      assert get_resp_header(req("/anything", opts, "chat.example"), "location") == ["https://chat.example/app/"]
    end

    test "a phone without an ARP entry cannot open", %{opts: opts} do
      assert req("/connect", opts, "192.168.50.1", {192, 168, 50, 99}).status == 503
    end

  end

  describe "Acme.Client" do
    alias Platform.Venue.Acme.Client

    test "the challenge value depends on the token and the account key" do
      key = Client.new_account_key()
      v = Client.txt_value("tok", key)
      assert v =~ ~r/^[A-Za-z0-9_-]{43}$/
      assert v == Client.txt_value("tok", key)
      refute v == Client.txt_value("tok2", key)
      refute v == Client.txt_value("tok", Client.new_account_key())
    end
  end

  # The format venue/prepare-secrets.sh writes.
  defp hash(password) do
    salt = :crypto.strong_rand_bytes(16)
    n = 10_000
    h = :crypto.pbkdf2_hmac(:sha256, password, salt, n, 32)
    "pbkdf2_sha256$#{n}$#{Base.encode64(salt)}$#{Base.encode64(h)}\n"
  end
end
