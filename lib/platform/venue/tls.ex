defmodule Platform.Venue.Tls do
  @moduledoc """
  The venue's certificate and the HTTPS front door that serves it.

  The certificate lives in `<state_dir>/tls` (`fullchain.pem`, `key.pem`,
  `status`). A build may carry a starting certificate in the read-only
  `:baked_tls_dir`; it is copied over on first boot, so the device answers
  HTTPS before its first renewal. `Platform.Venue.Acme` writes renewals here
  through `install/2`, which restarts the front door on the new files.
  """

  use GenServer
  use Toolbox.OriginLog

  @front_door :venue_front_door

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def dir, do: Path.join(Platform.Venue.state_dir(), "tls")
  def cert_path, do: Path.join(dir(), "fullchain.pem")
  def key_path, do: Path.join(dir(), "key.pem")

  def ready?, do: File.exists?(cert_path()) and File.exists?(key_path())

  @doc "The certificate's end of validity, or nil."
  def valid_until(pem \\ nil) do
    pem = pem || File.read!(cert_path())
    {:Validity, _from, until} = pem |> X509.Certificate.from_pem!() |> X509.Certificate.validity()
    X509.DateTime.to_datetime(until)
  rescue
    _ -> nil
  end

  @doc "The certificate's state: `%{valid_until, checked, result}`, or nil without a certificate."
  def status do
    case valid_until() do
      nil ->
        nil

      until ->
        st = read_status()

        checked =
          case Integer.parse(st["checked"] || "") do
            {t, _} -> DateTime.from_unix!(t)
            _ -> nil
          end

        %{valid_until: until, checked: checked, result: st["result"]}
    end
  end

  @doc "Records the outcome of a renewal check (\"ok\", \"failed\", \"not due\")."
  def record_check(result) do
    File.mkdir_p!(dir())
    File.write!(Path.join(dir(), "status"), "checked=#{System.os_time(:second)}\nresult=#{result}\n")
  end

  @doc "Writes a new certificate and key and restarts the front door on them."
  def install(fullchain_pem, key_pem), do: GenServer.call(__MODULE__, {:install, fullchain_pem, key_pem}, 30_000)

  @impl true
  def init(nil) do
    File.mkdir_p!(dir())
    File.chmod!(dir(), 0o700)
    copy_baked()
    {:ok, %{}, {:continue, :front_door}}
  end

  @impl true
  def handle_continue(:front_door, state) do
    if ready?(), do: start_front_door()
    {:noreply, state}
  end

  @impl true
  def handle_call({:install, fullchain, key}, _from, state) do
    write_atomic(key_path(), key, 0o600)
    write_atomic(cert_path(), fullchain, 0o644)
    :ssl.clear_pem_cache()
    Supervisor.terminate_child(Platform.Venue, @front_door)
    Supervisor.delete_child(Platform.Venue, @front_door)
    {:reply, start_front_door(), state}
  end

  defp copy_baked do
    baked = Platform.Venue.get(:baked_tls_dir)
    from_cert = Path.join(baked, "fullchain.pem")
    from_key = Path.join(baked, "key.pem")

    if not ready?() and File.exists?(from_cert) and File.exists?(from_key) do
      write_atomic(key_path(), File.read!(from_key), 0o600)
      write_atomic(cert_path(), File.read!(from_cert), 0o644)
      log("certificate copied from the firmware", :info)
    end
  end

  defp start_front_door do
    spec =
      Supervisor.child_spec(
        {Bandit,
         plug: Platform.Venue.FrontDoor,
         scheme: :https,
         port: 443,
         certfile: cert_path(),
         keyfile: key_path(),
         cipher_suite: :strong},
        id: @front_door
      )

    case Supervisor.start_child(Platform.Venue, spec) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      error ->
        log(["front door did not start: ", inspect(error)], :error)
        error
    end
  end

  defp read_status do
    case File.read(Path.join(dir(), "status")) do
      {:ok, text} -> Platform.Venue.Settings.parse(text)
      _ -> %{}
    end
  end

  defp write_atomic(path, data, mode) do
    tmp = path <> ".new"
    File.write!(tmp, data)
    File.chmod!(tmp, mode)
    File.rename!(tmp, path)
  end
end
