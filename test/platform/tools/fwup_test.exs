defmodule Platform.Tools.FwupTest do
  use ExUnit.Case, async: false

  import Platform.Test.FirmwareFixtures
  import Rewire

  alias Platform.Firmware.Source
  alias Platform.Tools.Fwup

  defmodule FwupOkMock do
    def cmd("sh", ["-c", command]) do
      send(self(), {:fwup, command})
      {"", 0}
    end
  end

  defmodule FwupFailMock do
    def cmd("sh", ["-c", command]) do
      send(self(), {:fwup, command})
      {"boom", 1}
    end
  end

  defmodule FwupRaiseMock do
    def cmd("sh", ["-c", _command]), do: raise("fwup crashed")
  end

  defmodule KVMock do
    def get("nerves_fw_devpath"), do: "/dev/mmcblk0"
  end

  defmodule RuntimeMock do
    def reboot, do: :ok
  end

  rewire(Fwup, System: FwupOkMock, KV: KVMock, Runtime: RuntimeMock, as: OkFwup)
  rewire(Fwup, System: FwupFailMock, KV: KVMock, Runtime: RuntimeMock, as: FailFwup)
  rewire(Fwup, System: FwupRaiseMock, KV: KVMock, Runtime: RuntimeMock, as: RaiseFwup)

  @moduletag :tmp_dir

  setup do
    previous = Application.get_env(:chat, :firmware_keys_raw)
    Application.put_env(:chat, :firmware_keys_raw, firmware_key_hex())
    on_exit(fn -> Application.put_env(:chat, :firmware_keys_raw, previous) end)
  end

  test "plain firmware goes to fwup unchanged and is removed", %{tmp_dir: dir} do
    plain = write_plain_firmware(dir)

    assert :ok = OkFwup.upgrade_from_file(plain)
    assert_received {:fwup, "fwup -i " <> ^plain <> " --apply" <> _}
    refute File.exists?(plain)
  end

  test "encrypted firmware goes to fwup decrypted, both files removed", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)
    dec = Source.dec_path()

    assert :ok = OkFwup.upgrade_from_file(enc)
    assert_received {:fwup, "fwup -i " <> ^dec <> " --apply" <> _}
    refute File.exists?(enc)
    refute File.exists?(dec)
  end

  test "fwup failure reports :upgrade_failed and cleans up", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert {:error, :upgrade_failed} = FailFwup.upgrade_from_file(enc)
    refute File.exists?(enc)
    refute File.exists?(Source.dec_path())
  end

  test "decrypt failure skips fwup and cleans up", %{tmp_dir: dir} do
    Application.put_env(:chat, :firmware_keys_raw, String.duplicate("ab", 32))
    enc = write_encrypted_firmware(dir)

    assert {:error, {:unknown_key, "630dcd"}} = OkFwup.upgrade_from_file(enc)
    refute_received {:fwup, _}
    refute File.exists?(enc)
    refute File.exists?(Source.dec_path())
  end

  test "crash while upgrading still cleans up", %{tmp_dir: dir} do
    enc = write_encrypted_firmware(dir)

    assert_raise RuntimeError, "fwup crashed", fn -> RaiseFwup.upgrade_from_file(enc) end
    refute File.exists?(enc)
    refute File.exists?(Source.dec_path())
  end
end
