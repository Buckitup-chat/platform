# This file is responsible for configuring your application and its
# dependencies.
#
# This configuration file is loaded before any dependency and is restricted to
# this project.
import Config

# Enable the Nerves integration with Mix
Application.start(:nerves_bootstrap)

# Customize non-Elixir parts of the firmware. See
# https://hexdocs.pm/nerves/advanced-configuration.html for details.

# VENUE_OVERLAY: files a venue build adds (venue/build-firmware.sh); kept out of git.
config :nerves, :firmware,
  rootfs_overlay: ["rootfs_overlay" | List.wrap(System.get_env("VENUE_OVERLAY"))]

# Set the SOURCE_DATE_EPOCH date for reproducible builds.
# See https://reproducible-builds.org/docs/source-date-epoch/ for more information

config :nerves, source_date_epoch: "1768644606"

if Mix.target() == :host do
  import_config "host.exs"
else
  import_config "target.exs"
end

import_config "platform/config.exs"
