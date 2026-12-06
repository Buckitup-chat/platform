defmodule Platform.Firmware.SourceTest do
  use ExUnit.Case, async: true

  import Platform.Test.FirmwareFixtures
  import Rewire

  alias Platform.Firmware.Source

  @other_key :binary.copy(<<7>>, 32)

  defmodule DiskFullMock do
    def path_available(_path), do: {:ok, 0}
  end

  defmodule DiskErrorMock do
    def path_available(_path), do: {:error, :df_failed}
  end

  rewire(Source, Maintenance: DiskFullMock, as: FullTmpSource)
  rewire(Source, Maintenance: DiskErrorMock, as: NoDfSource)

  @moduletag :tmp_dir

  test "plain firmware is used as is", %{tmp_dir: dir} do
    plain = write_plain_firmware(dir)

    assert {:ok, ^plain} = Source.prepare(plain, dec_path: dec(dir), keys: [firmware_key()])
    refute File.exists?(dec(dir))
  end

  test "encrypted firmware is decrypted to dec_path", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:ok, dec_path} = Source.prepare(enc, dec_path: dec(dir), keys: [firmware_key()])
    assert dec_path == dec(dir)
    assert File.read!(dec_path) == plain_firmware()
  end

  test "unknown key fails without writing the decrypted file", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:error, {:unknown_key, "630dcd"}} =
             Source.prepare(enc, dec_path: dec(dir), keys: [@other_key])

    refute File.exists?(dec(dir))
  end

  test "corrupt firmware fails without leaving the decrypted file", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)
    enc |> File.read!() |> binary_part(0, 40) |> then(&File.write!(enc, &1 <> "garbage"))

    assert {:error, reason} = Source.prepare(enc, dec_path: dec(dir), keys: [firmware_key()])
    assert reason in [:corrupt, :truncated]
    refute File.exists?(dec(dir))
  end

  test "not enough tmp space fails before decrypting", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:error, :no_tmp_space} =
             FullTmpSource.prepare(enc, dec_path: dec(dir), keys: [firmware_key()])

    refute File.exists?(dec(dir))
  end

  test "df failure skips the space check", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:ok, dec_path} = NoDfSource.prepare(enc, dec_path: dec(dir), keys: [firmware_key()])
    assert File.read!(dec_path) == plain_firmware()
  end

  test "tmp filling up while decrypting is :no_tmp_space", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:error, :no_tmp_space} =
             NoDfSource.prepare(enc, dec_path: "/dev/full", keys: [firmware_key()])
  end

  test "sweep removes leftovers and ignores missing files", %{tmp_dir: dir} do
    leftovers = [write_encrypted_firmware(dir), Path.join(dir, "platform.fw"), dec(dir)]

    assert :ok = Source.sweep(leftovers)
    refute Enum.any?(leftovers, &File.exists?/1)
  end

  defp dec(dir), do: Path.join(dir, "platform.fw.dec")
end
