defmodule Platform.Firmware.Source do
  @moduledoc """
  Turns a firmware file into one fwup can apply.

  Plain `.fw` is used as is. Encrypted `.fw.enc` (`Chat.Firmware.Crypt`) is decrypted into
  `@dec_path` on tmpfs, so plain firmware never touches persistent storage and power loss wipes it.
  """

  use Toolbox.OriginLog

  alias Chat.Db.Maintenance
  alias Chat.Firmware.Crypt
  alias Chat.Firmware.Crypt.Format
  alias Chat.Firmware.Keys

  @dec_path "/tmp/platform.fw.dec"
  @source_path "/data/platform.fw"
  @tmp_margin 20 * 1024 * 1024

  def dec_path, do: @dec_path
  def source_path, do: @source_path

  @doc "Path fwup should apply: the source itself when plain, `dec_path` when decrypted."
  @spec prepare(Path.t(), keyword()) :: {:ok, Path.t()} | {:error, atom()}
  def prepare(path, opts \\ []) do
    dec_path = Keyword.get(opts, :dec_path, @dec_path)

    if Crypt.encrypted?(path) do
      with :ok <- check_tmp_space(path, dec_path) do
        path
        |> Crypt.decrypt_file(dec_path, Keyword.get_lazy(opts, :keys, &Keys.all/0))
        |> tap(&log_failure(&1, path))
        |> tmp_full_as_no_space()
      end
    else
      {:ok, path}
    end
  end

  @doc "Removes leftovers of an upgrade interrupted by a crash."
  @spec sweep([Path.t()]) :: :ok
  def sweep(paths \\ [@dec_path, @source_path]), do: Enum.each(paths, &File.rm/1)

  # `df` failing skips the check: a full tmp then shows up as a write error while decrypting.
  defp check_tmp_space(path, dec_path) do
    needed = File.stat!(path).size + @tmp_margin

    case dec_path |> Path.dirname() |> Maintenance.path_available() do
      {:ok, available} when available < needed -> {:error, :no_tmp_space}
      _ -> :ok
    end
  end

  defp tmp_full_as_no_space({:error, {:write_failed, :enospc}}), do: {:error, :no_tmp_space}
  defp tmp_full_as_no_space(result), do: result

  defp log_failure({:ok, _}, _path), do: :ok

  defp log_failure({:error, reason}, path) do
    ["firmware decrypt failed: ", inspect(reason), ", key id ", key_id(path)]
    |> log(:error)
  end

  defp key_id(path) do
    path
    |> File.open!([:read, :binary], &IO.binread(&1, Format.header_size()))
    |> Format.parse_header()
    |> case do
      {:ok, %{key_id: id}} -> id
      _ -> "unknown"
    end
  end
end
