defmodule Platform.Tools.Fwup do
  @moduledoc """
  fwup tasks. Encrypted firmware is decrypted to tmpfs first (`Platform.Firmware.Source`);
  the source and the decrypted file are removed on success and on every failure.
  """

  use Toolbox.OriginLog

  alias Nerves.Runtime.KV
  alias Platform.Firmware.Source

  def upgrade(binary) do
    Source.source_path()
    |> tap(&File.write!(&1, binary))
    |> upgrade_from_file()
  after
    Source.sweep()
  end

  def upgrade_from_file(path) do
    path
    |> apply_firmware()
    |> tap(&report_result/1)
  after
    Source.sweep([path, Source.dec_path()])
  end

  defp apply_firmware(path) do
    with {:ok, fw_path} <- Source.prepare(path),
         {_, 0} <- run_upgrade(fw_path) do
      :ok
    else
      {:error, _} = error ->
        error

      {output, status} ->
        ["fwup exited with status ", to_string(status), ". Error output: ", output]
        |> log(:debug)

        {:error, :upgrade_failed}
    end
  end

  defp run_upgrade(path) do
    System.cmd("sh", [
      "-c",
      "fwup -i #{path} --apply --task upgrade " <>
        "--no-unmount -d #{KV.get("nerves_fw_devpath")}"
    ])
  end

  defp report_result(result) do
    case result do
      :ok ->
        "firmware upgrade succeeded" |> log(:debug)
        schedule_reboot()

      {:error, reason} ->
        ["firmware upgrade failed: ", inspect(reason)] |> log(:debug)
    end
  end

  defp schedule_reboot do
    spawn(fn ->
      :timer.sleep(1000)
      Nerves.Runtime.reboot()
    end)
  end
end
