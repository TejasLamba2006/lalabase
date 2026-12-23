# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Checks the files behind the names under `assets:`. Each lies in the asset folder of the
      # plugin, where the asset pipeline looks for files of its kind.
      class AssetFiles
        DIRECTORIES = { stylesheets: 'app/assets/stylesheets', controllers: 'app/assets/javascripts', modules: 'app/assets/javascripts' }.freeze

        # The identifiers of the Stimulus controllers of Lalabase, from the names of their files
        # as app/javascript/controllers/index.js builds them.
        def self.core_controllers
          files = ::Dir.glob('**/*_controller.js', base: Rails.root.join('app/javascript/controllers'))
          files.map { |file| file.delete_suffix('_controller.js').gsub('/', '--').tr('_', '-') }
        end

        def initialize(names, root)
          @names = names
          @root = ::File.realpath(root)
        end

        def check(assets)
          check_controllers(assets.fetch(:controllers, {}).keys)
          DIRECTORIES.each do |part, directory|
            files = assets.fetch(part, [])
            files = files.values if files.is_a?(::Hash)
            files.each { |file| check_file("assets.#{part}: #{Wording.show(file)}", directory, file) }
          end
        end

        private

        def check_controllers(identifiers)
          taken = (identifiers & self.class.core_controllers).first
          reject :controller_identifier_taken, "assets.controllers: #{Wording.show(taken)} is a controller of Lalabase" if taken
        end

        def check_file(name, directory, file)
          path = ::File.join(@root, directory, file)
          reject :asset_missing, "#{name} is no file below #{directory} of the plugin" unless ::File.file?(path)
          folder = ::File.join(directory, @names.folder)
          # The folder itself may be a link to another folder of the plugin, as a build leaves it.
          real_folder = ::File.realpath(::File.join(@root, folder))
          reject :asset_outside_folder, "#{name} lies behind a link to a folder that is not inside the plugin" unless real_folder.start_with?("#{@root}/")
          return if ::File.realpath(path).start_with?("#{real_folder}/")

          reject :asset_outside_folder, "#{name} is a link that leads out of #{folder} of the plugin"
        end

        def reject(code, reason) = raise(Rejection.new(code, reason))
      end
    end
  end
end
