defmodule Platform.Venue.Settings do
  @moduledoc """
  The venue's settings file: `KEY=value` or `KEY="value"` lines, the format of
  captive-mvp's config.env, read once at start. Holds the portal texts and the
  DNS API token, so it lives in the firmware built on the
  venue's own device and never in the repository.
  """

  use Agent

  @defaults %{
    "VENUE_NAME" => "Our venue",
    "OPEN_MINUTES" => "180",
    "TEXT_WELCOME" => "Free Wi-Fi",
    "TEXT_CONNECT" => "Connect",
    "TEXT_ONLINE" => "You are online.",
    "TEXT_RETRY" => "Could not connect. Please try again.",
    "TEXT_BUCKITUP" => "Open BuckitUp",
    "TEXT_BUCKITUP_VPN" => "Does not open? Turn off VPN on your phone.",
    "BUCKITUP_ACME_ALIAS" => "",
    "DEDYN_TOKEN" => "",
    "ACME_DIRECTORY" => ""
  }

  def start_link(opts) do
    path = Keyword.get_lazy(opts, :path, fn -> Platform.Venue.get(:settings_file) end)
    Agent.start_link(fn -> load(path) end, name: __MODULE__)
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "A setting's value; \"\" when it is neither in the file nor a default."
  def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key, ""))

  def load(path) do
    case File.read(path) do
      {:ok, text} -> Map.merge(@defaults, parse(text))
      {:error, _} -> @defaults
    end
  end

  @doc "Parses `KEY=value` lines; no shell expansion, as captive-mvp's portal."
  def parse(text) do
    text
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#") or not String.contains?(&1, "=")))
    |> Map.new(fn line ->
      [key, value] = String.split(line, "=", parts: 2)
      {String.trim(key), unquote_value(String.trim(value))}
    end)
  end

  defp unquote_value(<<q, _::binary>> = value) when q in [?", ?'] and byte_size(value) >= 2 do
    if :binary.last(value) == q,
      do: binary_part(value, 1, byte_size(value) - 2),
      else: strip_comment(value)
  end

  defp unquote_value(value), do: strip_comment(value)

  defp strip_comment(value), do: value |> String.split(" #", parts: 2) |> hd() |> String.trim()
end
