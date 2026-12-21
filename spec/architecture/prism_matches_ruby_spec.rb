# frozen_string_literal: true

require 'rails_helper'

# What: the prism gem of the bundle numbers the nodes of a syntax tree as the parser
#       inside the running Ruby does.
# Why:  Ruby finds the failing call of an error by such a number (error_highlight), and
#       so does the source on Rails' error page. A gem that numbers them otherwise makes
#       both quote another line, or none, without an error of its own. prism 2.3 did that
#       on Ruby 4.0: a request spec went red because the page quoted the spec itself.
# How:  asks for the place of one known call. Red after an update of prism or of Ruby:
#       compare the two in docs/ast_version.md of the gem, then move the line in the Gemfile.
RSpec.describe 'The prism gem and the parser of the running Ruby' do
  it 'agree on the call an error came from' do
    line = __LINE__ + 2
    error = begin
      raise 'on purpose'
    rescue RuntimeError => e
      e
    end

    expect(error.backtrace_locations.first).to have_attributes(absolute_path: __FILE__, lineno: line)
    expect(ErrorHighlight.spot(error)).to include(
      first_lineno: line, first_column: 6, last_column: 11, snippet: "      raise 'on purpose'\n"
    )
  end
end
