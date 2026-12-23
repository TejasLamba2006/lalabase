# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Something an operator should know about an accepted plugin.
      Warning = ::Data.define(:code, :text) do
        def initialize(code:, text:) = super(code:, text: Wording.sentence(text).freeze)
      end
    end
  end
end
