defmodule Platform.Firmware.BuildKeys do
  @moduledoc """
  Firmware keys on the build host, read from `BUCKITUP_FW_KEYS` by the `firmware.*` mix tasks.

  Parsing is chat's (`Chat.Firmware.Keys.parse!/1`) and the duplicate-id rule mirrors
  `Chat.Firmware.Keys.validate!/0`, so the build host and the device agree on what a valid
  key list is. Errors carry key ids and entry positions only, never keys.
  """

  alias Chat.Firmware.Keys

  @env "BUCKITUP_FW_KEYS"

  @doc "Parses and validates the keys. Raises `ArgumentError` on malformed entries or duplicate ids."
  @spec load!(String.t() | nil) :: [binary()]
  def load!(raw \\ System.get_env(@env)) do
    raw
    |> Keys.parse!()
    |> tap(&reject_duplicate_ids!/1)
  end

  defp reject_duplicate_ids!(keys) do
    keys
    |> Enum.map(&Keys.key_id/1)
    |> Enum.with_index(1)
    |> Enum.group_by(fn {id, _} -> id end, fn {_, position} -> position end)
    |> Enum.find(fn {_id, positions} -> length(positions) > 1 end)
    |> case do
      nil ->
        :ok

      {id, positions} ->
        raise ArgumentError,
              "firmware keys: duplicate key id #{id} at entries #{Enum.join(positions, ", ")}"
    end
  end

  @doc "The last key, or the one with `key_id`. Raises `ArgumentError` when there is none."
  @spec pick!([binary()], String.t() | nil) :: binary()
  def pick!(keys, key_id) do
    case {keys, key_id} do
      {[], _} -> raise ArgumentError, "#{@env} is empty, no key to encrypt with"
      {keys, nil} -> List.last(keys)
      {keys, key_id} -> Enum.find(keys, &(Keys.key_id(&1) == key_id)) || unknown_id!(keys, key_id)
    end
  end

  defp unknown_id!(keys, key_id) do
    known = Enum.map_join(keys, ", ", &Keys.key_id/1)
    raise ArgumentError, "firmware keys: no key with id #{key_id} in #{@env} (known: #{known})"
  end

  @doc "A new random 32-byte key whose id collides with none of `existing`."
  @spec gen_key([binary()], (-> binary())) :: binary()
  def gen_key(existing, random \\ fn -> :crypto.strong_rand_bytes(32) end) do
    taken = MapSet.new(existing, &Keys.key_id/1)

    random
    |> Stream.repeatedly()
    |> Enum.find(&(Keys.key_id(&1) not in taken))
  end

  @spec env_name() :: String.t()
  def env_name, do: @env
end
