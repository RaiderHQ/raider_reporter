# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require_relative "sandbox"

# The gem as a user gets it: built from this version and installed in a folder of its own.
# Building and installing takes a while and no spec changes the result, so the files share it.
module InstalledGem
  ROOT = File.expand_path("../..", __dir__)

  def self.dir
    @dir ||= begin
      gems = Dir.mktmpdir("raider-installed")
      at_exit { FileUtils.rm_rf(gems) }
      package = File.join(gems, "raider_reporter.gem")
      env = own_settings(File.join(gems, "home"))
      [%W[gem build raider_reporter.gemspec --output #{package}],
       %W[gem install --local --no-document --install-dir #{gems} #{package}]].each do |command|
        out, status = Bundler.with_unbundled_env { Open3.capture2e(env, *command, chdir: ROOT) }
        raise "#{command.first(2).join(' ')} failed: #{out}" unless status.success?
      end
      gems
    end
  end

  # RubyGems reads settings and keeps a cache in the home folder, so it gets an empty one
  def self.own_settings(home)
    FileUtils.mkdir_p(home)
    ENV.keys.grep(Sandbox::SETTINGS).to_h { |name| [name, nil] }.merge("HOME" => home, "USERPROFILE" => home)
  end
end
