defmodule Mix.Tasks.FirmwareTasksTest do
  # Mutates the BUCKITUP_FW_KEYS env var and the Mix shell
  use ExUnit.Case, async: false

  alias Chat.Firmware.Keys
  alias Mix.Tasks.Firmware.{Decrypt, Encrypt, GenKey}

  @moduletag :tmp_dir

  @key_a String.duplicate("a", 64)
  @key_b String.duplicate("b", 64)

  setup do
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      System.delete_env("BUCKITUP_FW_KEYS")
    end)
  end

  test "encrypt → decrypt round-trip yields identical firmware", %{tmp_dir: dir} do
    plain = write_firmware(dir)
    use_keys([@key_a, @key_b])

    Encrypt.run(~w(--in #{plain} --prefix #{dir}/platform.1.2.3))
    encrypted = Path.join(dir, "platform.1.2.3.#{id(@key_b)}.fw.enc")
    assert File.exists?(encrypted)

    Decrypt.run([encrypted])
    assert File.read!(plain) == dir |> Path.join("platform.1.2.3.fw") |> File.read!()
  end

  test "--ext names the output and decrypt restores the original extension", %{tmp_dir: dir} do
    plain = dir |> Path.join("image.1.2.3.zip") |> tap(&File.write!(&1, "sd card image"))
    use_keys([@key_a])

    Encrypt.run(~w(--in #{plain} --prefix #{dir}/image.1.2.3 --ext zip))
    File.rm!(plain)

    Decrypt.run([Path.join(dir, "image.1.2.3.#{id(@key_a)}.zip.enc")])
    assert "sd card image" == File.read!(plain)
  end

  test "--key-id picks that key", %{tmp_dir: dir} do
    plain = write_firmware(dir)
    use_keys([@key_a, @key_b])

    Encrypt.run(~w(--in #{plain} --prefix #{dir}/platform --key-id #{id(@key_a)}))

    assert dir |> Path.join("platform.#{id(@key_a)}.fw.enc") |> File.exists?()
  end

  test "--validate writes nothing and reports the id", %{tmp_dir: dir} do
    use_keys([@key_a])

    Encrypt.run(~w(--validate --prefix #{dir}/platform))

    assert_received {:mix_shell, :info, [message]}
    assert message =~ id(@key_a)
    assert [] == File.ls!(dir)
  end

  test "encrypt fails clearly on bad env or key id", %{tmp_dir: dir} do
    plain = write_firmware(dir)

    use_keys([])
    assert_raise Mix.Error, ~r/is empty/, fn -> Encrypt.run(~w(--in #{plain})) end

    use_keys([@key_a, @key_b, @key_a])
    assert_raise Mix.Error, ~r/duplicate key id/, fn -> Encrypt.run(~w(--in #{plain})) end

    use_keys([@key_a])
    assert_raise Mix.Error, ~r/no key with id 000000/, fn -> Encrypt.run(~w(--key-id 000000)) end
  end

  test "decrypt with an unknown key fails", %{tmp_dir: dir} do
    plain = write_firmware(dir)
    use_keys([@key_a])
    Encrypt.run(~w(--in #{plain} --out #{dir}/fw.enc))

    use_keys([@key_b])

    assert_raise Mix.Error, ~r/unknown_key/, fn -> Decrypt.run(["#{dir}/fw.enc"]) end
  end

  test "gen_key prints a key that parses and an id not in use" do
    use_keys([@key_a])

    GenKey.run([])

    assert_received {:mix_shell, :info, [message]}
    [_, hex] = Regex.run(~r/key: ([0-9a-f]{64})/, message)
    [key] = Keys.parse!(hex)
    assert message =~ "id:  #{Keys.key_id(key)}"
    refute Keys.key_id(key) == id(@key_a)
  end

  defp write_firmware(dir) do
    dir
    |> Path.join("platform.fw")
    |> tap(&File.write!(&1, :crypto.strong_rand_bytes(3 * 1024 * 1024 + 17)))
  end

  defp use_keys(hex_keys), do: System.put_env("BUCKITUP_FW_KEYS", Enum.join(hex_keys, ","))

  defp id(hex), do: hex |> Base.decode16!(case: :lower) |> Keys.key_id()
end
