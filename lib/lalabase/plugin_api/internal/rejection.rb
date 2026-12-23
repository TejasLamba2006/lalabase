# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # The violation that ends the checks of a registration. Specs and later pages go by the
      # `code`, which stays when the wording changes. The message is the reason.
      class Rejection < Error
        attr_reader :code

        def initialize(code, reason)
          @code = code
          super(Wording.sentence(reason))
        end
      end
    end
  end
end
