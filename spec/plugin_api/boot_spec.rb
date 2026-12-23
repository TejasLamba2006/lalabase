# frozen_string_literal: true

require 'rails_helper'
require 'open3'

# What this process cannot show any more: it has booted, so I18n knows every file, and another
# spec may have loaded the test kit.
RSpec.describe Lalabase::PluginApi, 'while Lalabase boots', :ci_guard do
  def boot(plugins)
    script = Rails.root.join('spec/plugin_api/boot_process.rb').to_s
    Open3.popen3({ 'RAILS_ENV' => 'test' }, RbConfig.ruby, script, *plugins.flat_map { |id, root| [id, root.to_s] }, chdir: Rails.root.to_s) do |stdin, stdout, stderr, process|
      stdin.close
      output, errors = [stdout, stderr].map { |stream| Thread.new { stream.read } }
      # A boot takes three seconds. The limit is for one that hangs.
      Process.kill('KILL', process.pid) unless process.join(180)
      expect(process.value).to be_success, errors.value
      JSON.parse(output.value.lines.last)
    end
  end

  it 'judges a plugin by its files, survives a rejection and starts anew after a reload' do
    result = boot('sample-plugin' => sample_plugin_root, 'german-plugin' => plugin_directory('german-plugin', 'config/locales/en.yml': nil))
    results = { 'sample-plugin' => 'accepted', 'german-plugin' => 'name: german_plugin.name has no text in English' }
    first, *after_reload = result['prepared']
    booted = result['booted']

    expect(first).to include('results' => results, 'known' => [])
    expect(first['locale_files']).to be < booted['locale_files']
    expect(booted['known']).to match_array(results.keys)
    expect(after_reload.first).to include('results' => results, 'known' => [], 'locale_files' => booted['locale_files'])
    # Of two texts for one key the last one counts. So the first question already needs the order that I18n gets later.
    expect(first['order']).to eq(booted['order'])
    expect(after_reload.first['order']).to eq(booted['order'])
    expect(result['test_kit']).to be(false)
  end
end
