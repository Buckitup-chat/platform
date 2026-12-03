defmodule Platform.Firmware.BuildKeysTest do
  use ExUnit.Case, async: true

  alias Chat.Firmware.Keys
  alias Platform.Firmware.BuildKeys

  @key_a String.duplicate("a", 64)
  @key_b String.duplicate("b", 64)

  describe "load!/1" do
    test "parses a comma-separated key list" do
      assert [_, _] = BuildKeys.load!("#{@key_a}, #{@key_b}")
    end

    test "empty or missing env gives no keys" do
      assert [] == BuildKeys.load!("")
      assert [] == BuildKeys.load!(nil)
    end

    test "duplicate ids fail with positions, not keys" do
      error =
        assert_raise ArgumentError, fn -> BuildKeys.load!("#{@key_a},#{@key_b},#{@key_a}") end

      assert error.message =~ "duplicate key id"
      assert error.message =~ "entries 1, 3"
      refute error.message =~ @key_a
    end

    test "malformed entry fails without echoing it" do
      error = assert_raise ArgumentError, fn -> BuildKeys.load!("#{@key_a},nothex") end

      assert error.message =~ "entry 2"
      refute error.message =~ "nothex"
    end
  end

  describe "pick!/2" do
    test "defaults to the last key" do
      [_, b] = keys = BuildKeys.load!("#{@key_a},#{@key_b}")

      assert b == BuildKeys.pick!(keys, nil)
    end

    test "picks the key by id" do
      [a, _] = keys = BuildKeys.load!("#{@key_a},#{@key_b}")

      assert a == BuildKeys.pick!(keys, Keys.key_id(a))
    end

    test "unknown id lists the known ids" do
      [a, _] = keys = BuildKeys.load!("#{@key_a},#{@key_b}")

      error = assert_raise ArgumentError, fn -> BuildKeys.pick!(keys, "000000") end

      assert error.message =~ "no key with id 000000"
      assert error.message =~ Keys.key_id(a)
    end

    test "no keys is an error" do
      no_keys = BuildKeys.load!("")

      assert_raise ArgumentError, ~r/is empty/, fn -> BuildKeys.pick!(no_keys, nil) end
    end
  end

  describe "gen_key/2" do
    test "returns a key that parses back" do
      key = BuildKeys.gen_key([])

      assert [^key] = key |> Base.encode16(case: :lower) |> Keys.parse!()
    end

    test "skips keys whose id is already taken" do
      [taken] = BuildKeys.load!(@key_a)
      fresh = :crypto.strong_rand_bytes(32)
      random = sequence([taken, taken, fresh])

      assert fresh == BuildKeys.gen_key([taken], random)
    end

    defp sequence(values) do
      {:ok, agent} = Agent.start_link(fn -> values end)
      fn -> Agent.get_and_update(agent, fn [value | rest] -> {value, rest} end) end
    end
  end
end
