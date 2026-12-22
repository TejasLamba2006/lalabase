# frozen_string_literal: true

module Lalabase
  module PluginApi
    TicketCounts = ::Data.define(:readable, :open, :parked, :done)
  end
end
