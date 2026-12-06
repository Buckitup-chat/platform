defmodule Mix.Tasks.Firmware.Encrypt do
  @shortdoc "Encrypts firmware into a .fw.enc release asset"
  @moduledoc """
  Encrypts a firmware image with a key from `BUCKITUP_FW_KEYS`.

      mix firmware.encrypt [--key-id ID] [--in PATH] [--prefix NAME [--ext EXT] | --out PATH] [--validate]

    * `--key-id` — key to use; defaults to the **last** key in `BUCKITUP_FW_KEYS`
    * `--in` — plain firmware; defaults to `_build/<target>_<env>/nerves/images/platform.fw`
    * `--prefix` — output is `<NAME>.<key_id>.<EXT>.enc`; defaults to `platform`
    * `--ext` — extension of the plain file kept in the output name; defaults to `fw`
      (`make zip` encrypts the SD card image archive with `--ext zip`)
    * `--out` — exact output path, overrides `--prefix`
    * `--validate` — only check the keys and `--key-id`, print the id, write nothing

  Rotation: the release that introduces a new key must be encrypted with the previous one,
  devices in the field don't know the new key yet:

      FW_KEY_ID=<previous id> make image      # or --key-id <previous id>
  """

  use Mix.Task

  alias Chat.Firmware.Crypt
  alias Chat.Firmware.Keys
  alias Platform.Firmware.BuildKeys

  @switches [
    key_id: :string,
    in: :string,
    out: :string,
    prefix: :string,
    ext: :string,
    validate: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches)
    Mix.Task.run("compile")

    key = BuildKeys.load!() |> BuildKeys.pick!(opts[:key_id])
    id = Keys.key_id(key)

    if opts[:validate] do
      Mix.shell().info("firmware keys ok, encrypting with key #{id}")
    else
      encrypt(opts, key, id)
    end
  rescue
    e in ArgumentError -> Mix.raise(Exception.message(e))
  end

  defp encrypt(opts, key, id) do
    src = opts[:in] || default_input()
    dst = opts[:out] || "#{opts[:prefix] || "platform"}.#{id}.#{opts[:ext] || "fw"}.enc"

    if !File.regular?(src), do: Mix.raise("firmware not found: #{src}")

    {:ok, _} = Crypt.encrypt_file(src, dst, key)
    Mix.shell().info("#{src} → #{dst} (key #{id})")
  end

  defp default_input, do: "_build/#{Mix.target()}_#{Mix.env()}/nerves/images/platform.fw"
end
