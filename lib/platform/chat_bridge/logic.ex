defmodule Platform.ChatBridge.Logic do
  @moduledoc "Logic for Chat Admin panel"

  alias Platform.Tools.Fwup

  alias Chat.Storage.Unit
  alias Chat.Storage.Units
  alias Platform.ChatBridge.Lan
  alias Platform.ChatBridge.Wifi
  alias Platform.Sensor.Weigh
  alias Platform.UsbDrives.Drive

  if :host == Application.compile_env(:platform, :target) do
    @internet_monitor Platform.Emulator.InternetMonitor
  else
    @internet_monitor Platform.Network.InternetMonitor
  end

  def get_wifi_settings do
    Wifi.get_wifi_settings()
    |> mark(:wifi_settings)
  rescue
    _ -> error(:getting_wifi_settings)
  end

  def set_wifi_settings(ssid, password \\ nil) do
    Wifi.set_wifi_settings(ssid, password)
    |> mark(:updated_wifi_settings)
  rescue
    _ -> error(:updating_wifi_settings)
  end

  def get_lan_profile do
    Lan.get_profile() |> mark(:lan_profile)
  rescue
    _ -> error(:getting_lan_profile)
  end

  def get_lan_known_profiles do
    Lan.profiles() |> mark(:lan_known_profiles)
  end

  def get_lan_ip do
    Lan.get_ip_address() |> mark(:lan_ip)
  rescue
    _ -> error(:getting_lan_ip)
  end

  def set_lan_profile(profile) do
    Lan.set_profile(profile) |> mark(:updated_lan_profile)
  rescue
    _ -> error(:updating_lan_profile)
  end

  def get_internet_state, do: @internet_monitor.online?() |> mark(:internet)

  def get_device_log do
    ram_log =
      case RamoopsLogger.read() do
        {:ok, dump} -> dump |> String.replace("\n\n", "\n")
        _ -> nil
      end

    {ram_log, RingLogger.get()}
    |> mark(:device_log)
  end

  def unmount_main do
    case Units.by_role(:main) do
      {:ok, %Unit{id: device}} ->
        Drive.terminate(device)
        :unmounted

      :error ->
        :ignored
    end
    |> mark(:unmounted_main)
  end

  def get_gpio24_impedance_status do
    {:ok, gpio} = Circuits.GPIO.open(24, :output)

    Circuits.GPIO.read(gpio)
    |> mark(:gpio24_impedance_status)
  end

  def toggle_gpio24_impendance do
    {:ok, gpio} = Circuits.GPIO.open(24, :output)
    new_value = if Circuits.GPIO.read(gpio) == 1, do: 0, else: 1

    :ok = Circuits.GPIO.write(gpio, new_value)
    {:gpio24_impedance_status, new_value}
  end

  def connect_to_weight_sensor({type, name}, opts) do
    Weigh.poll(type, name, opts)
    |> mark(:weight_sensor_connection)
  end

  def upgrade_firmware(binary) do
    case Fwup.upgrade(binary) do
      :ok -> :firmware_upgraded
      {:error, reason} -> {:firmware_upgrade, {:error, reason}}
    end
  end

  def upgrade_firmware_from_url(url) do
    alias Platform.ChatBridge.FirmwareDownloader

    with {:ok, path} <- FirmwareDownloader.download(url),
         :ok <- Fwup.upgrade_from_file(path) do
      {:github_firmware_upgrade, :done}
    else
      {:error, reason} -> {:github_firmware_upgrade, {:error, reason}}
    end
  end

  defp mark(x, label), do: {label, x}
  defp error(x), do: {:error, x}
end
