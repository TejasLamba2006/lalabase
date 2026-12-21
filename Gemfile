# frozen_string_literal: true

source 'https://rubygems.org'

# Core Rails dependencies
gem 'foreman'
gem 'minitest', '~> 6.1'        # Keep Rails' test dependency on the Ruby-4-compatible 5.x line.
gem 'pg', '~> 1.7'              # Use PostgreSQL as the database for Active Record
gem 'pg_search'
gem 'puma', '>= 8.0.3'          # Puma web server for production
gem 'rails', '~> 8.1.4'
gem 'sprockets-rails'           # The original asset pipeline for Rails

# JavaScript & Frontend
gem 'importmap-rails'           # Use JavaScript with ESM import maps
gem 'stimulus-rails'            # Hotwire's modest JavaScript framework
gem 'turbo-rails'               # Hotwire's SPA-like page accelerator
# Tailwind stays on version 3, for good: Tailwind 4 changes input path, syntax and
# config. The second line holds the Tailwind binary itself below 4, whatever a
# later tailwindcss-rails would pull in. Dependabot ignores both from 4 on.
gem 'tailwindcss-rails', '~> 3.3.2'
gem 'tailwindcss-ruby', '< 4'
# gem 'sassc-rails'               # SassC for asset pipeline - temporarily disabled due to build issues
gem 'commonmarker', '~> 3.0'    # GFM-Markdown → HTML (comrak/Rust, GFM-nativ) für den Wiki-Rückweg
gem 'diff-lcs', '~> 1.6'        # Line diff for Wiki note version history (prod: was test-only transitive)
# lexxy is held at 0.9.18: 0.9.33 turns the guard against foreign hosts red
# (no_runtime_cdn_guard_spec; a comment in its script quotes an image address of Google's
# font host). A newer version comes with a look at that script, not with a weekly update.
gem 'lexxy', '0.9.18'           # Lexical-based ActionText editor (Wiki notes only; Trix stays elsewhere)
gem 'redcarpet'
gem 'reverse_markdown'          # HTML → GFM-Markdown für die Wiki markdown_body-Projektion
gem 'rouge'                     # Syntax highlighting for documentation code blocks
# GHSA-8qw7-6phv-7q6p needs 4.14.0 or later; the pin holds one patch line.
gem 'view_component', '~> 4.25.0'

gem 'dotenv-rails' # Loads environment variables from .env
# gem 'hiredis'

# JSON APIs
# Hold json on 2.x: json 3 drops the create_additions option, which sprockets 4.2 still
# passes (the app no longer boots), and changes how a lone surrogate parses (MCP specs).
# Moving to 3.x is its own change, together with sprockets >= 4.3.
gem 'json', '~> 2.21'

# The locked Linux binary excludes Ruby 4; compile the compatible source gem.
gem 'ffi', require: false, force_ruby_platform: true

# Hold prism on 2.1: Ruby's error_highlight finds the failing call by the number a syntax
# node has in Ruby's own parser. 2.2 and later number the nodes otherwise than Ruby 4.0
# does, so error messages and the error page quote a wrong line, or none
# (prism_matches_ruby_spec). A newer line comes with a Ruby that numbers them alike.
gem 'prism', '~> 2.1.0', require: false

# Miscellaneous
gem 'csv' # CSV exports; no longer a default gem in Ruby 3.4
gem 'ostruct' # Admin activity presenters; no longer a default gem in Ruby 4.0
gem 'RedCloth', '~> 4.3' # Textile-to-HTML conversion library
# gem 'tzinfo-data', platforms: %i[windows jruby mswin mingw] # Time zone data for Windows

# Performance
gem 'bootsnap', require: false # Speeds up boot times through caching

# User authentication
gem 'devise', '~> 5.0.4' # Flexible authentication solution for Rails

# Billing master data (doc/billing_stammdaten_plan.md §6)
gem 'countries' # ISO-3166 countries + subdivisions; feeds Accounts::BillingRules
# VAT-ID check, OFFLINE only (E4): #valid_checksum? is pure syntax plus check
# digit and issues no HTTP. The online VIES lookup (#exists?) stays unused on
# purpose -- Stripe verifies authoritatively and reports back by webhook, and a
# VIES outage must never block a form submit.
gem 'valvat'

# File processing
gem 'rubyzip', '~> 3.7' # ZIP file handling; >= 3.4.0 closes CVE-2026-85396 (path traversal in Entry#extract)

# Development and test groups
group :development, :test do
  # gem 'debug', platforms: %i[mri windows], require: 'debug/prelude' # Debugging tool
  # brakeman is held at 7.0.0: 7.1 gives two frozen entries of config/brakeman.ignore a new
  # fingerprint and reports them as new. A newer version comes with those two read again.
  gem 'brakeman', '7.0.0', require: false # Static analysis security scanner

  gem 'letter_opener' # Display emails in the browser
  gem 'pg_query' # SQL query normalization (required by prosopite with PostgreSQL)
  # Keep pg_query's dependency in this group and avoid its Ruby-incompatible Linux binary.
  gem 'google-protobuf', require: false, force_ruby_platform: true
  gem 'prosopite' # N+1 query detection
  gem 'rails-controller-testing'
  gem 'rubocop-rails-omakase', require: false # Omakase Ruby/Rails style guide
end

group :development do
  gem 'erb_lint', require: false # ERB template linting
  gem 'guard'
  gem 'guard-rspec', require: false
  gem 'i18n-tasks'
  gem 'rubocop', require: false # Ruby static code analyzer and formatter
  gem 'web-console' # Use console on exceptions pages
end

group :test do
  gem 'capybara', '~> 3.40' # System testing framework
  gem 'database_cleaner-active_record', '~> 2.2' # Clean database between tests
  gem 'factory_bot_rails', '~> 6.5.1' # Optional, for factories
  gem 'faker', '~> 3.8' # Faker for generating test data
  gem 'rspec-rails', '~> 8.1.0'
  gem 'selenium-webdriver' # WebDriver for Capybara
  gem 'shoulda-matchers'
  gem 'simplecov', require: false # Test coverage reports
end

# Additional tools
# acts_as_tenant stays on version 1, for good: version 2 fails our factories on
# tenant_mismatch. Dependabot ignores it from 2 on.
gem 'acts_as_tenant', '~> 1.0'  # Multi-tenancy support for Rails
gem 'annotaterb'
gem 'anthropic', '~> 2.23'      # Anthropic Claude API wrapper (official)
gem 'googleauth', '~> 1.18'     # Service-account OAuth2 token mint for Vertex AI (pure Ruby, no google-cloud SDK)
gem 'mcp', '~> 1.14'            # Official Model Context Protocol SDK (MCP server, Claude Code -> Lalabase)
gem 'parser', '~> 3.3'          # Ruby AST parser (M6 — Layer-1 code symbol extraction)
gem 'pry-rails'                 # Enhanced Rails console with Pry
gem 'ruby-openai', '~> 8.3'     # OpenAI API wrapper
# Lalabase::Llm::PublicEndpointAdapter takes over Net::HTTP#timeouted_connect, which
# 0.6.0 does not have; the adapter refuses to load without it. Ruby 4.0.7 ships 0.9.1;
# the adapter spec is green on 0.10. A newer line is fine once it is green there too.
gem 'net-http', '~> 0.11.1'
gem 'ruby_tree_sitter', '~> 2.1' # TypeScript/JS AST parser (M10 — Layer-1). Precompiled multi-platform runtime; grammar (.so/.dylib) built from vendored C sources.

# Text extraction
gem 'docx', '~> 0.13.3' # For text extraction from .docx files; 0.10.1+ accepts rubyzip 3
gem 'neighbor'
gem 'pdf-reader', '~> 2.16.0' # For PDF text extraction
gem 'rtf', '~> 0.3.3' # For RTF file support, if desired

gem 'image_processing', '~> 2.3' # active storage & active text
gem 'mini_magick' # image processing, shrinking images
gem 'mission_control-jobs' # Job queue monitoring interface for Solid Queue
gem 'pundit', '~> 2.5'
gem 'pundit-matchers', '~> 4.0', groups: %i[development test]
gem 'rack-attack', '~> 6.7' # Rate limiting and request throttling
gem 'redis', '~> 6.1' # Cache store (staging/production); no longer a job backend
# image_processing 2 no longer depends on ruby-vips, so the app names it itself. Not
# required by Bundler: Active Storage loads it at boot and switches vips off when
# libvips is missing (a CI step before libvips is installed), as before
# image_processing 2. Requiring it here made such a boot crash instead.
gem 'ruby-vips', '~> 2.3', require: false
gem 'solid_queue', '~> 1.7' # The only job backend (Rails 8 native)
gem 'whatlanguage', '~> 1.0'
