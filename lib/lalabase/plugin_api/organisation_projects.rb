# frozen_string_literal: true

module Lalabase
  module PluginApi
    OrganisationProjects = ::Data.define(:organisation, :projects) do
      def initialize(organisation:, projects:)
        super(organisation: organisation, projects: projects.dup.freeze)
      end
    end
  end
end
