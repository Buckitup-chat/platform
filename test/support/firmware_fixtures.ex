defmodule Platform.Test.FirmwareFixtures do
  @moduledoc "Plain and `Chat.Firmware.Crypt`-encrypted firmware files for upgrade tests."

  alias Chat.Firmware.Crypt

  @plain :binary.copy("firmware bytes ", 20)
  @key_hex "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"

  def plain_firmware, do: @plain

  @doc "Hex of the key the fixtures encrypt with (key id `630dcd`)."
  def firmware_key_hex, do: @key_hex
  def firmware_key, do: Base.decode16!(@key_hex, case: :lower)

  def write_plain_firmware(dir) do
    dir
    |> Path.join("platform.fw")
    |> tap(&File.write!(&1, @plain))
  end

  def write_encrypted_firmware(dir) do
    {:ok, enc} =
      dir
      |> write_plain_firmware()
      |> Crypt.encrypt_file(Path.join(dir, "platform.fw.enc"), firmware_key(), chunk_size: 64)

    enc
  end
end
