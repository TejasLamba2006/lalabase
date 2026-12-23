# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Copies whatever a plugin hands over into frozen strings, symbols, numbers, hashes and
      # lists. Everything else becomes a mark that only says what it was. The checks work on the
      # copy, so they never call a method of a foreign object, and a manifest that is changed
      # after its registration changes nothing here.
      #
      # The value can be an object that answers no method. So its kind is asked of the class
      # (Module#===), and its content is read through the methods of the core classes.
      class PlainCopy
        Mark = ::Data.define(:description) do
          def inspect = description
        end

        # A manifest is five levels deep and holds a few dozen values. The limits are for a
        # structure that contains itself.
        MAX_DEPTH = 10
        MAX_VALUES = 10_000

        SIZES = { ::Hash => ::Hash.instance_method(:size), ::Array => ::Array.instance_method(:size) }.freeze
        PAIRS = ::Hash.instance_method(:each_pair)
        ITEMS = ::Array.instance_method(:each)
        CLASS_OF = ::Kernel.instance_method(:class)
        NAME_OF = ::Module.instance_method(:name)

        # One count for the whole value, so the verdict is one for the whole value: which part
        # crosses the limit depends on the order of the keys.
        def self.call(value)
          copier = new
          copy = copier.copy(value)
          copier.full? ? copier.too_large(value) : copy
        end

        def initialize
          @values = 0
        end

        def full? = @values > MAX_VALUES

        def too_large(value)
          case value
          when ::Hash then Mark.new('a Hash that is too large')
          else Mark.new('an Array that is too large')
          end
        end

        def copy(value, depth = 0)
          case value
          when ::String then text(value)
          when ::Symbol then symbol(value)
          when ::Integer, true, false, nil then value
          # The one value that does not equal itself, and a repetition is known by `==`.
          when ::Float then value.nan? ? Mark.new('a number that is not a number') : value
          when ::Hash then room?(::Hash, value, depth) ? table(value, depth + 1) : too_large(value)
          when ::Array then room?(::Array, value, depth) ? list(value, depth + 1) : too_large(value)
          else Mark.new("an object of #{class_name(value)}")
          end
        end

        private

        # The name of a class is text of the plugin as well: a class takes any text as its
        # temporary name.
        def class_name(value)
          name = NAME_OF.bind_call(CLASS_OF.bind_call(value))
          return 'an unnamed class' if name.nil?

          name = text(name)
          name.is_a?(Mark) ? 'a class with an unreadable name' : name
        end

        def room?(type, value, depth)
          @values += SIZES.fetch(type).bind_call(value)
          depth < MAX_DEPTH && !full?
        end

        def table(value, depth)
          result = {}
          PAIRS.bind_call(value) { |key, item| result[copy(key, depth)] = copy(item, depth) }
          result.freeze
        end

        def list(value, depth)
          result = []
          ITEMS.bind_call(value) { |item| result << copy(item, depth) }
          result.freeze
        end

        def symbol(value)
          name = text(value.name)
          name.is_a?(Mark) ? name : name.to_sym
        end

        def text(value)
          result = ::String.new(value)
          result = result.encoding == ::Encoding::BINARY ? result.force_encoding(::Encoding::UTF_8) : result.encode(::Encoding::UTF_8)
          return Mark.new('text that is no valid UTF-8') unless result.valid_encoding?
          return Mark.new('text with a null byte') if result.include?("\0")

          result.freeze
        rescue ::EncodingError
          Mark.new('text that is no valid UTF-8')
        end
      end
    end
  end
end
