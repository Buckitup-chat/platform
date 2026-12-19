defmodule Platform.Venue.Acme do
  @moduledoc """
  Keeps the venue's certificate renewed. Checks a few minutes after boot and
  then twice a day; renews when there is no certificate or it has less than
  30 days left. Needs internet on the uplink and the DNS API token in the
  settings (`DEDYN_TOKEN`, `BUCKITUP_ACME_ALIAS`); without them it records
  the check as failed and tries again later. A rate limit is retried when
  Let's Encrypt says it may be.

  The account key is kept in `<state_dir>/acme/account.pem`.
  """

  use GenServer
  use Toolbox.OriginLog

  alias Platform.Venue.Acme.Client
  alias Platform.Venue.Acme.Desec
  alias Platform.Venue.Settings
  alias Platform.Venue.Tls

  @first_check_ms :timer.minutes(3)
  @check_every_ms :timer.hours(12)
  @retry_ms :timer.hours(1)
  @renew_before_days 30

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Runs a check now (from IEx): renews if due."
  def check_now, do: send(__MODULE__, :check)

  @impl true
  def init(nil) do
    Process.send_after(self(), :check, @first_check_ms)
    {:ok, %{running: nil}}
  end

  @impl true
  def handle_info(:check, %{running: nil} = state) do
    if due?() do
      task = Task.Supervisor.async_nolink(Platform.TaskSupervisor, &renew/0)
      {:noreply, %{state | running: task.ref}}
    else
      Tls.record_check("not due")
      Process.send_after(self(), :check, @check_every_ms)
      {:noreply, state}
    end
  end

  def handle_info(:check, state), do: {:noreply, state}

  def handle_info({ref, result}, %{running: ref} = state) do
    Process.demonitor(ref, [:flush])
    Process.send_after(self(), :check, next_check(result))
    {:noreply, %{state | running: nil}}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{running: ref} = state) do
    log(["renewal crashed: ", inspect(reason)], :error)
    Tls.record_check("failed")
    Process.send_after(self(), :check, @retry_ms)
    {:noreply, %{state | running: nil}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp next_check(:ok), do: @check_every_ms
  defp next_check({:error, {:acme, _, _, seconds}}) when is_integer(seconds) and seconds > 60, do: :timer.seconds(seconds + 2)
  defp next_check(_), do: @retry_ms

  defp due? do
    case Tls.ready?() && Tls.valid_until() do
      %DateTime{} = until -> DateTime.diff(until, DateTime.utc_now(), :day) < @renew_before_days
      _ -> true
    end
  end

  defp renew do
    token = Settings.get("DEDYN_TOKEN")
    zone = Settings.get("BUCKITUP_ACME_ALIAS")

    result =
      if token == "" or zone == "" do
        {:error, :no_dns_credentials}
      else
        directory = with "" <- Settings.get("ACME_DIRECTORY"), do: Client.letsencrypt()

        Client.issue(
          domain: Platform.Venue.get(:domain),
          account_key: account_key(),
          directory: directory,
          dns_set: &Desec.set_txt(token, zone, &1),
          dns_clear: fn -> Desec.clear_txt(token, zone) end,
          dns_wait_ms: 120_000
        )
      end

    case result do
      {:ok, %{fullchain: fullchain, key: key}} ->
        Tls.install(fullchain, key)
        Tls.record_check("ok")
        log(["certificate renewed, valid until ", inspect(Tls.valid_until())], :info)
        :ok

      {:error, reason} = error ->
        Tls.record_check("failed")
        log(["renewal failed: ", inspect(reason)], :warning)
        error
    end
  end

  defp account_key do
    path = Path.join([Platform.Venue.state_dir(), "acme", "account.pem"])

    case File.read(path) do
      {:ok, pem} ->
        X509.PrivateKey.from_pem!(pem)

      {:error, _} ->
        key = Client.new_account_key()
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, X509.PrivateKey.to_pem(key))
        File.chmod!(path, 0o600)
        key
    end
  end
end
