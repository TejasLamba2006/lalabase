# frozen_string_literal: true

module Lalabase
  module PluginApi
    # What came of registering a plugin: accepted, or rejected for one reason.
    class Registration
      attr_reader :rejection_reason

      def initialize(rejection_reason = nil)
        @rejection_reason = rejection_reason.dup.freeze
        freeze
      end

      def accepted? = rejection_reason.nil?
    end
  end
end
