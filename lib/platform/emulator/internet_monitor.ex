defmodule Platform.Emulator.InternetMonitor do
  @moduledoc "Host stand-in for `Platform.Network.InternetMonitor`: no VintageNet there, always online"

  def online?, do: true
end
