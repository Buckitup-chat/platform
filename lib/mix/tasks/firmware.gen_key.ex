defmodule Mix.Tasks.Firmware.GenKey do
  @shortdoc "Generates a new firmware encryption key"
  @moduledoc """
  Prints a new 32-byte hex firmware key and its id.

      mix firmware.gen_key

  The id never collides with a key already in `BUCKITUP_FW_KEYS`. Append the key to the
  **end** of `BUCKITUP_FW_KEYS` — keys are append-only, old ones decrypt old releases.

  Rotation: devices learn a new key only from the firmware that carries it, so the release
  that introduces the key must still be encrypted with the previous one:

      FW_KEY_ID=<previous id> make image
  """

  use Mix.Task

  alias Chat.Firmware.Keys
  alias Platform.Firmware.BuildKeys

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("compile")

    key = BuildKeys.load!() |> BuildKeys.gen_key()

    Mix.shell().info("""
    key: #{Base.encode16(key, case: :lower)}
    id:  #{Keys.key_id(key)}

    Append the key to the end of #{BuildKeys.env_name()} (comma-separated).\
    """)
  rescue
    e in ArgumentError -> Mix.raise(Exception.message(e))
  end
end
