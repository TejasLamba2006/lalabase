# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Which plugins an operator has switched on. A plugin is off until a system setting says
      # otherwise: a gem that enters the bundle shows nothing by itself.
      #
      # Entry point: enabled
      module Switches
        class << self
          def key(id) = "plugin.#{id}.enabled"

          # The entries of the accepted plugins that are on, sorted by identifier. One statement
          # for all of them, and none without a plugin. Nothing is kept between two calls, so a
          # changed setting counts at the next one.
          def enabled
            plugins = Registry.accepted
            return [] if plugins.empty?

            on = SystemSetting.where(key: plugins.map { |plugin| key(plugin.id) }, data_type: 'boolean', value: 'true').pluck(:key)
            plugins.select { |plugin| on.include?(key(plugin.id)) }
          end
        end
      end
    end
  end
end
