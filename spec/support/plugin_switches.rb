# frozen_string_literal: true

# Switches plugins on or off for an example, the way Lalabase::PluginApi::Internal::Switches
# reads it. SystemSetting.set would not do: for a key it does not know it writes a string.
#
# Not a part of the test kit: that one is for the specs of a plugin, this one for those of Lalabase.
module PluginSwitches
  def switch_plugins(*ids, on: true)
    SystemSetting.upsert_all(ids.map { |id| { key: "plugin.#{id}.enabled", data_type: 'boolean', value: on.to_s } }, unique_by: :key)
  end
end

RSpec.configure { |config| config.include PluginSwitches }
