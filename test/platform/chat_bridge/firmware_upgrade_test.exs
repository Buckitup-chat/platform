defmodule PlatformTest.ChatBridge.FirmwareUpgradeTest do
  use ExUnit.Case, async: true

  import Rewire

  alias Platform.ChatBridge.Logic

  defmodule FwupOkMock do
    def upgrade(_binary), do: :ok
    def upgrade_from_file(_path), do: :ok
  end

  defmodule FwupUnknownKeyMock do
    def upgrade(_binary), do: {:error, {:unknown_key, "630dcd"}}
    def upgrade_from_file(_path), do: {:error, {:unknown_key, "630dcd"}}
  end

  rewire(Logic, Fwup: FwupOkMock, as: OkLogic)
  rewire(Logic, Fwup: FwupUnknownKeyMock, as: UnknownKeyLogic)

  test "successful upgrade" do
    assert :firmware_upgraded = OkLogic.upgrade_firmware("fw")
  end

  test "failure reason reaches chat as {:firmware_upgrade, {:error, reason}}" do
    assert {:firmware_upgrade, {:error, {:unknown_key, "630dcd"}}} =
             UnknownKeyLogic.upgrade_firmware("fw")
  end
end
