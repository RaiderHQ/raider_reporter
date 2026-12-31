# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

# The gem as a user gets it: built from this version and installed in a folder of its own.
# Building and installing takes a while and no spec changes the result, so the files share it.
module InstalledGem
  ROOT = File.expand_path("../..", __dir__)

  def self.dir
    @dir ||= begin
      gems = Dir.mktmpdir("raider-installed")
      at_exit { FileUtils.rm_rf(gems) }
      package = File.join(gems, "raider_reporter.gem")
      [%W[gem build raider_reporter.gemspec --output #{package}],
       %W[gem install --local --no-document --install-dir #{gems} #{package}]].each do |command|
        out, status = Bundler.with_unbundled_env { Open3.capture2e(*command, chdir: ROOT) }
        raise "#{command.first(2).join(' ')} failed: #{out}" unless status.success?
      end
      gems
    end
  end
end
