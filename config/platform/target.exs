import Config

# Use shoehorn to start the main application. See the shoehorn
# docs for separating out critical OTP applications such as those
# involved with firmware updates.

config :shoehorn,
  init: [:nerves_runtime, :nerves_pack],
  app: Mix.Project.config()[:app],
  overlay: [{:nerves_time, :stopped}]

# Nerves Runtime can enumerate hardware devices and send notifications via
# SystemRegistry. This slows down startup and not many programs make use of
# this feature.

# config :nerves_runtime, :kernel, use_system_registry: false

# Erlinit can be configured without a rootfs_overlay. See
# https://github.com/nerves-project/erlinit/ for more information on
# configuring erlinit.

config :nerves,
  erlinit: [
    hostname_pattern: "nerves-%s"
  ]

# Chat.TimeKeeper manages time — disable NervesTime's ntpd as a safety net
config :nerves_time, :servers, []

# Configure the device for SSH IEx prompt access and firmware updates
#
# * See https://hexdocs.pm/nerves_ssh/readme.html for general SSH configuration
# * See https://hexdocs.pm/ssh_subsystem_fwup/readme.html for firmware updates

keys =
  [
    Path.join([System.user_home!(), ".ssh", "buckit.id_rsa.pub"]),
    Path.join([System.user_home!(), ".ssh", "id_rsa.pub"]),
    Path.join([System.user_home!(), ".ssh", "id_ecdsa.pub"]),
    Path.join([System.user_home!(), ".ssh", "id_ed25519.pub"])
  ]
  |> Enum.filter(&File.exists?/1)

if keys == [] and System.get_env("NERVES_AUTHORIZED_KEYS") == nil,
  do:
    Mix.raise("""
    No SSH public keys found in ~/.ssh. An ssh authorized key is needed to
    log into the Nerves device and update firmware on it using ssh.
    See your project's config.exs for this error message.
    """)

# NERVES_AUTHORIZED_KEYS: an authorized_keys file whose keys are added too.
extra_keys =
  case System.get_env("NERVES_AUTHORIZED_KEYS") do
    nil ->
      []

    path ->
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "#"))
  end

config :nerves_ssh,
  authorized_keys: Enum.map(keys, &File.read!/1) ++ extra_keys

#############################
##
## Venue mode (lib/platform/venue.ex, venue/README.md)
##
#############################
# VENUE_SETTINGS names the venue's settings file (KEY=value lines, as
# captive-mvp's config.env): Wi-Fi name, password and country, the address on
# the Wi-Fi and the BuckitUp domain are taken from it at build time.
venue =
  case System.get_env("VENUE_SETTINGS") do
    nil ->
      nil

    path ->
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#") or not String.contains?(&1, "=")))
      |> Map.new(fn line ->
        [key, value] = String.split(line, "=", parts: 2)
        value = String.trim(value)

        value =
          case value do
            <<q, rest::binary>> when q in [?", ?'] and byte_size(rest) > 0 ->
              if String.ends_with?(rest, <<q>>),
                do: String.slice(rest, 0..-2//1),
                else: value

            _ ->
              value |> String.split(" #", parts: 2) |> hd() |> String.trim()
          end

        {String.trim(key), value}
      end)
  end

#############################
##
## SSL or HTTP-only
##
#############################
domain =
  cond do
    domain = System.get_env("DOMAIN") -> domain
    venue && venue["BUCKITUP_DOMAIN"] not in [nil, ""] -> venue["BUCKITUP_DOMAIN"]
    true -> "demo.buckitup.org"
  end

domain_to_file_prefix = fn domain ->
  String.replace(domain, ".", "_")
end

chat_vsn = Application.spec(:chat, :vsn) |> to_string
cert_src_dir = "../cert/#{domain}"
cert_deploy_dir = "../chat/priv/certs"
cert_image_dir = "../chat-#{chat_vsn}/priv/certs"
File.rm_rf!(cert_deploy_dir)

ssl_cacertfile = "#{domain_to_file_prefix.(domain)}.ca-bundle"
ssl_certfile = "#{domain_to_file_prefix.(domain)}.crt"
ssl_keyfile = "priv.key"

cert_present? =
  [ssl_cacertfile, ssl_certfile, ssl_keyfile]
  |> Enum.map(&Path.join([cert_src_dir, &1]))
  |> Enum.all?(&File.exists?/1)

if venue do
  # Platform.Venue.FrontDoor serves 443 and calls the endpoint in-process;
  # the portal has port 80. The endpoint's own listener stays on loopback.
  config :chat, ChatWeb.Endpoint,
    url: [host: domain, scheme: "https", port: 443],
    http: [ip: {127, 0, 0, 1}, port: 4000],
    check_origin: ["//#{domain}"]
else
if cert_present? do
  File.mkdir_p!(cert_deploy_dir)

  [ssl_cacertfile, ssl_certfile, ssl_keyfile]
  |> Enum.map(fn filename ->
    File.cp!(Path.join([cert_src_dir, filename]), Path.join([cert_deploy_dir, filename]))
  end)

  config :chat, ChatWeb.Endpoint,
    url: [host: domain],
    http: [ip: {0, 0, 0, 0}, port: 80],
    https: [
      port: 443,
      cipher_suite: :strong,
      cacertfile: [cert_image_dir, ssl_cacertfile] |> Path.join(),
      certfile: [cert_image_dir, ssl_certfile] |> Path.join(),
      keyfile: [cert_image_dir, ssl_keyfile] |> Path.join()
    ],
    check_origin: ["//#{domain}"]
else
  config :chat, ChatWeb.Endpoint,
    http: [ip: {0, 0, 0, 0}, port: 80],
    url: [host: domain, scheme: "http"],
    check_origin: false
end
end

config :chat, :domain, domain
config :chat, :device_id_module, Platform.DeviceId

File.write!("built_for_domain", domain)

# maybe_usb =
#   if config_env() == :dev,
#     do: [{"usb0", %{type: VintageNetDirect}}],
#     else: []

# Configure the network using vintage_net
# See https://github.com/nerves-networking/vintage_net for more information
lan_as_dhcp_client = %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}

lan_as_internet_replacement = %{
  type: VintageNetEthernet,
  dhcpd: %{
    start: {192, 168, 24, 10},
    end: {192, 168, 24, 250},
    options: %{
      dns: [{192, 168, 25, 1}],
      subnet: {255, 255, 255, 0},
      router: [{192, 168, 24, 1}],
      domain: domain,
      search: [domain]
    }
  },
  ipv4: %{
    address: {192, 168, 24, 1},
    method: :static,
    prefix_length: 24,
    name_servers: [{192, 168, 24, 1}]
  }
}

config :platform, :lan_profiles,
  internet: lan_as_dhcp_client,
  no_internet: lan_as_internet_replacement

wlan_as_access_point = %{
  type: VintageNetWiFi,
  dhcpd: %{
    start: {192, 168, 25, 10},
    end: {192, 168, 25, 250},
    options: %{
      dns: [{192, 168, 25, 1}],
      subnet: {255, 255, 255, 0},
      router: [{192, 168, 25, 1}],
      domain: domain,
      search: [domain]
    }
  },
  ipv4: %{
    address: {192, 168, 25, 1},
    method: :static,
    prefix_length: 24,
    name_servers: [{192, 168, 25, 1}]
  },
  vintage_net_wifi: %{
    networks: [
      %{
        key_mgmt: :wpa_psk,
        mode: :ap,
        psk: "buckitup",
        ssid: "BuckitUp.app",
        proto: "RSN",
        pairwise: "CCMP",
        group: "CCMP"
      }
    ]
  }
}

# A venue's Wi-Fi: its name, password (empty: an open network, the portal is
# the gate) and address; eth0 takes the venue's internet by DHCP.
{eth0_config, wlan0_config, regulatory_domain, ap_address} =
  if venue do
    ap_string = if venue["AP_ADDRESS"] in [nil, ""], do: "192.168.50.1", else: venue["AP_ADDRESS"]
    {:ok, {a, b, c, _} = ap} = ap_string |> to_charlist() |> :inet.parse_ipv4_address()

    network =
      case Map.get(venue, "WIFI_PASSWORD", "") do
        "" ->
          %{mode: :ap, ssid: Map.fetch!(venue, "SSID"), key_mgmt: :none}

        psk ->
          %{
            mode: :ap,
            ssid: Map.fetch!(venue, "SSID"),
            key_mgmt: :wpa_psk,
            psk: psk,
            proto: "RSN",
            pairwise: "CCMP",
            group: "CCMP"
          }
      end

    wlan = %{
      wlan_as_access_point
      | dhcpd: %{
          start: {a, b, c, 10},
          end: {a, b, c, 250},
          options: %{
            dns: [ap],
            subnet: {255, 255, 255, 0},
            router: [ap],
            domain: domain,
            search: [domain]
          }
        },
        ipv4: %{address: ap, method: :static, prefix_length: 24, name_servers: [ap]},
        vintage_net_wifi: %{networks: [network]}
    }

    {lan_as_dhcp_client, wlan, Map.get(venue, "COUNTRY", "00"), ap}
  else
    {lan_as_internet_replacement, wlan_as_access_point, "00", {192, 168, 25, 1}}
  end

config :platform, :ap_address, ap_address

if venue do
  config :platform, :venue,
    domain: domain,
    wlan: "wlan0",
    ap_address: ap_address,
    state_dir: "/root/venue",
    # Files the build puts into the firmware (VENUE_OVERLAY, venue/build-firmware.sh)
    settings_file: "/etc/venue/venue.env",
    password_file: "/etc/venue/admin_password",
    baked_tls_dir: "/etc/venue/tls"
end

config :vintage_net,
  regulatory_domain: regulatory_domain,
  # Uncomment following to disable config change persistance. It need to be commented to allow wifi modification
  # persistence: VintageNet.Persistence.Null,
  internet_host_list: [{ap_address |> :inet.ntoa() |> to_string(), 80}],
  additional_name_servers: [],
  config: [
    {"eth0", eth0_config},
    {"wlan0", wlan0_config},
    {"usb0",
     %{
       type: VintageNetDirect,
       ipv4: %{
         method: :static,
         address: {192, 168, 26, 1},
         prefix_length: 24
       },
       dhcpd: %{
         start: {192, 168, 26, 10},
         end: {192, 168, 26, 250},
         options: %{
           dns: [{192, 168, 26, 1}],
           subnet: {255, 255, 255, 0},
           router: [{192, 168, 26, 1}],
           domain: domain,
           search: [domain]
         }
       }
     }}
  ]

# Enable verbose logging for VintageNetWiFi to diagnose wpa_supplicant issues
config :vintage_net_wifi,
  verbose: true,
  wpa_supplicant_options: ["-d"]

config :mdns_lite,
  # The `host` key specifies what hostnames mdns_lite advertises.  `:hostname`
  # advertises the device's hostname.local. For the official Nerves systems, this
  # is "nerves-<4 digit serial#>.local".  mdns_lite also advertises
  # "nerves.local" for convenience. If more than one Nerves device is on the
  # network, delete "nerves" from the list.

  host: [:hostname, "nerves"],
  ttl: 120,

  # Forbidding advertising services over wifi
  excluded_ifnames: ["eth0", "wlan0", "lo"],

  # Advertise the following services over mDNS.
  services: [
    # %{
    #   protocol: "ssh",
    #   transport: "tcp",
    #   port: 22
    # },
    # %{
    #   protocol: "sftp-ssh",
    #   transport: "tcp",
    #   port: 22
    # },
    # %{
    #   protocol: "epmd",
    #   transport: "tcp",
    #   port: 4369
    # }
  ]

# Chat endpoint config
config :chat, ChatWeb.Endpoint,
  render_errors: [view: ChatWeb.ErrorView, accepts: ~w(html json), layout: false],
  pubsub_server: Chat.PubSub,
  live_view: [signing_salt: "N+hZlbsm"],
  cache_static_manifest: "priv/static/cache_manifest.json",
  # Possibly not needed, but doesn't hurt
  # http: [port: {:system, "PORT"}],
  #  http: [port: 80],
  # url: [host: System.get_env("APP_NAME") <> ".gigalixirapp.com", port: 443]
  # A build for a real device sets its own SECRET_KEY_BASE: the fallback is public.
  secret_key_base:
    System.get_env("SECRET_KEY_BASE") ||
      "HEY05EB1dFVSu6KykKHuS4rQPQzSHv4F7mGVB/gnDLrIu75wE/ytBXy2TaL3A6RA",
  server: true,
  code_reloader: false

maybe_nerves_local =
  if config_env() == :dev,
    do: ["http://nerves.local"],
    else: []

config :chat, :admin_cub_db_file, "/root/admin_db_v2"

config :chat, :set_time, true
config :chat, :timekeeper_path, "/root/timekeeper_time"

config :chat,
  data_pid: nil,
  write_budget: 0,
  mode: :internal,
  flags: [],
  writable: :no

config :platform, :tmp_size, "1G"

config :logger,
  backends: [RamoopsLogger, RingLogger],
  compile_time_purge_matching: [
    [application: :ssl, level_lower_than: :error]
  ]

# config :phoenix, :json_library, Jason
# config :phoenix, :json_library, Poision

# Do not print debug messages in production

# Import target specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
# Uncomment to use target specific configurations

# import_config "#{Mix.target()}.exs"
