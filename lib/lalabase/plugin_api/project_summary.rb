# frozen_string_literal: true

module Lalabase
  module PluginApi
    ProjectSummary = ::Data.define(:id, :name, :organisation_id, :created_on, :tickets) do
      def initialize(id:, name:, organisation_id:, created_on:, tickets:)
        super(id: id.to_s.dup.freeze, name: name.dup.freeze, organisation_id: organisation_id.to_s.dup.freeze,
              created_on: created_on.dup.freeze, tickets: tickets)
      end
    end
  end
end
