defmodule Mix.Tasks.Firmware.Decrypt do
  @shortdoc "Decrypts a .fw.enc release asset into plain firmware"
  @moduledoc """
  Decrypts an encrypted firmware file with the keys from `BUCKITUP_FW_KEYS`.

      mix firmware.decrypt <file.fw.enc> [--out PATH]

  The key is picked by the id in the file header. `--out` defaults to the input name
  without the key id and `.enc`: `platform.<version>.<id>.fw.enc` → `platform.<version>.fw`,
  `image.<version>.<id>.zip.enc` → `image.<version>.zip`.
  """

  use Mix.Task

  alias Chat.Firmware.Crypt
  alias Platform.Firmware.BuildKeys

  @impl Mix.Task
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: [out: :string])
    Mix.Task.run("compile")

    src =
      case paths do
        [src] -> src
        _ -> Mix.raise("usage: mix firmware.decrypt <file.fw.enc> [--out PATH]")
      end

    dst = opts[:out] || plain_name(src)
    keys = BuildKeys.load!()

    case Crypt.decrypt_file(src, dst, keys) do
      {:ok, _} -> Mix.shell().info("#{src} → #{dst}")
      {:error, reason} -> Mix.raise("cannot decrypt #{src}: #{inspect(reason)}")
    end
  rescue
    e in ArgumentError -> Mix.raise(Exception.message(e))
  end

  defp plain_name(src) do
    cond do
      src =~ ~r/\.[0-9a-f]{6}\.\w+\.enc$/ ->
        String.replace(src, ~r/\.[0-9a-f]{6}\.(\w+)\.enc$/, ".\\1")

      String.ends_with?(src, ".enc") ->
        String.replace_suffix(src, ".enc", "")

      true ->
        src <> ".fw"
    end
  end
end
