# frozen_string_literal: true

module Lalabase
  module PluginApi
    OrganisationRef = ::Data.define(:id, :name, :accent_color) do
      def initialize(id:, name:, accent_color:)
        super(id: id.to_s.dup.freeze, name: name.dup.freeze, accent_color: accent_color&.dup&.freeze)
      end
    end
  end
end
