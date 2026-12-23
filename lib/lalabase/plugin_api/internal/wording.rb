# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # The texts of the registration are read by operators, in a log or on a page. They are
      # English and one line long, and none of them shows an absolute path.
      module Wording
        # Text in quotes that begins with a slash, or a slash where a path can begin, and what
        # follows it. That is the start of a text, or behind a space, a quote, an opening bracket
        # and the like. The name of a folder hardly ends in one of these, so a relative path stays
        # as it is.
        ABSOLUTE_PATH = %r{(?<=")/[^"]*(?=")|(?<![^[:space:]"'`(\[\{<=:,;|\\])/[^\s"']*[^\s"'/]}
        LONGEST_VALUE = 120

        def self.line(text)
          text.scrub.gsub(/[[:cntrl:]]+/, ' ').gsub(ABSOLUTE_PATH) { |path| ".../#{::File.basename(path)}" }
        end

        # A value as it stands in the code of the plugin, cut where it is very long.
        def self.show(value)
          text = line(value.inspect)
          text.length > LONGEST_VALUE ? "#{text.first(LONGEST_VALUE)}..." : text
        end
      end
    end
  end
end
