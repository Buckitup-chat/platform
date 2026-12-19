defmodule Platform.Venue do
  @moduledoc """
  Venue mode: the device is a venue's guest Wi-Fi with BuckitUp on its domain.

  * `Platform.Venue.Portal` answers HTTP on port 80: a page with a "Connect"
    button that opens the phone's internet (`Platform.Venue.Gate`), then a
    link to BuckitUp.
  * `Platform.Venue.FrontDoor` answers HTTPS on 443 and hands the chat
    endpoint only what the web app and the old interface use; the /electric
    table views need the owner's password.
  * `Platform.Venue.Acme` keeps a Let's Encrypt certificate for the domain,
    proven over DNS-01 through a deSEC zone the domain's challenge points to.

  Turned on at build time by `VENUE_SETTINGS` (venue/README.md); without it
  `config/0` is nil and nothing here starts.
  """

  use Supervisor

  @doc "Build-time venue config, or nil when the firmware is not a venue build."
  def config, do: Application.get_env(:platform, :venue)

  def enabled?, do: config() != nil

  def get(key), do: Keyword.fetch!(config(), key)

  @doc "The venue's address on its Wi-Fi as a string, e.g. \"192.168.50.1\"."
  def ap_address, do: get(:ap_address) |> :inet.ntoa() |> to_string()

  def state_dir, do: get(:state_dir)

  def start_link(_opts), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    File.mkdir_p!(state_dir())

    children = [
      Platform.Venue.Settings,
      Platform.Venue.Gate,
      Supervisor.child_spec(
        {Bandit, plug: Platform.Venue.Portal, scheme: :http, port: 80},
        id: :venue_portal
      ),
      Platform.Venue.Tls,
      Platform.Venue.Acme
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
