# frozen_string_literal: true

module Lalabase
  # The plugin API is under construction. There is no compatibility guarantee
  # until the changelog announces one.
  module PluginApi
    VERSION = '1.0'
    SUPPORTED_VERSIONS = [VERSION].freeze

    class Error < StandardError; end
    class OutOfContext < Error; end
  end
end
