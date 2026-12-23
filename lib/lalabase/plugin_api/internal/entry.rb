# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # One plugin in the registry. `manifest` is the frozen copy of what was registered, `code`
      # names the violation of a rejected plugin, `warnings` are those of an accepted one.
      Entry = ::Data.define(:id, :manifest, :package, :registration, :code, :warnings) do
        def initialize(id:, manifest:, package:, registration: Registration.new, code: nil, warnings: [].freeze)
          super
        end

        delegate :accepted?, to: :registration

        def same_data?(manifest, package) = self.manifest == manifest && self.package == package
      end
    end
  end
end
