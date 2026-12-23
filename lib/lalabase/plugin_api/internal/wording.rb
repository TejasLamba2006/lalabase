# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # The texts of the registration are read by operators, in a log or on a page. They are
      # English and one line long, and none of them shows an absolute path. Where a path begins is
      # read from the text: of a path with a space in it, in the message of an unexpected error,
      # the log line keeps what stands behind the space.
      module Wording
        # Text in quotes that begins with a slash, or a slash where a path can begin, and what
        # follows it. That is the start of a text, or behind a space, a quote, an opening bracket
        # and the like. The name of a folder hardly ends in one of these, so a relative path stays
        # as it is.
        ABSOLUTE_PATH = %r{(?<=")/[^"]*(?=")|(?<![^[:space:]"'`(\[\{<=:,;|\\])/[^\s"']*[^\s"'/]}
        # What nobody sees in a line: a line break and the other control characters, a sign that
        # only formats, whatever else `inspect` writes as a backslash and a code, and a sign that
        # is drawn as nothing (a filler, a variation selector, and three blanks Unicode does not
        # mark as such).
        UNSEEN = /(?:[^[:print:]]|\p{Cf}|\p{Default_Ignorable_Code_Point}|[\u2800\u{1D159}\u{16FE4}])+/
        LONGEST_VALUE = 120
        LONGEST_SENTENCE = 500
        MOST_NAMES = 5

        def self.line(text)
          seen(text).gsub(ABSOLUTE_PATH) { |path| ".../#{::File.basename(path)}" }
        end

        # A reason or a warning: one line, cut where a plugin made it very long.
        def self.sentence(text)
          text = line(text)
          text.length > LONGEST_SENTENCE ? "#{text.first(LONGEST_SENTENCE)}..." : text
        end

        # The first names of a list, and how many more there are.
        def self.few(names)
          shown = names.first(MOST_NAMES).join(', ')
          names.size > MOST_NAMES ? "#{shown} and #{names.size - MOST_NAMES} more" : shown
        end

        # A value as it stands in the code of the plugin, cut where it is very long.
        def self.show(value)
          text = line(seen(value).inspect)
          text.length > LONGEST_VALUE ? "#{text.first(LONGEST_VALUE)}..." : text
        end

        # The value with a space for what nobody sees. Left in, `inspect` would put a letter in
        # front of a path that stands behind it, and the path would stay.
        def self.seen(value)
          case value
          when ::String then utf8(value).gsub(UNSEEN, ' ')
          when ::Symbol then seen(value.name).to_sym
          when ::Array then value.map { |item| seen(item) }
          when ::Hash then value.to_h { |key, item| [seen(key), seen(item)] }
          else value
          end
        end

        # The message of an error can come in any encoding, or as bytes in none.
        def self.utf8(text)
          text = text.encoding == ::Encoding::BINARY ? text.dup.force_encoding(::Encoding::UTF_8) : text.encode(::Encoding::UTF_8, invalid: :replace, undef: :replace)
          text.scrub
        rescue ::EncodingError
          text.dup.force_encoding(::Encoding::UTF_8).scrub
        end
        private_class_method :seen, :utf8
      end
    end
  end
end
