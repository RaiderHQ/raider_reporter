# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "fake_raider"

# Runs the real executable and real RSpec suites in a throwaway project: a home folder of its own,
# no CI variables from the machine the specs run on, and a local server for Raider, GitHub and Azure.
module Sandbox
  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  EXE = File.join(ROOT, "exe", "raider-reporter")
  # Where programs look for the user's settings besides HOME, and options added to every run.
  SETTINGS = /\A(XDG_|SPEC_OPTS\z|GEMRC\z|GEM_SPEC_CACHE\z)/
  INHERITED = /\A(RAIDER_|GITHUB_|SYSTEM_|BUILD_|GIT_|TF_BUILD\z|TEST_ENV_NUMBER\z|PARALLEL_TEST|(?i:https?_proxy)\z)/

  def self.included(group)
    group.let(:sandbox) { File.realpath(Dir.mktmpdir("raider-sandbox")) }
    group.let(:project) { File.join(sandbox, "project").tap { |dir| FileUtils.mkdir_p(dir) } }
    group.let(:home) { File.join(sandbox, "home").tap { |dir| FileUtils.mkdir_p(dir) } }
    group.after do
      @servers&.each(&:close)
      FileUtils.rm_rf(sandbox)
    end
  end

  def clean_env(extra = {})
    ENV.keys.grep(Regexp.union(INHERITED, SETTINGS)).to_h { |name| [name, nil] }.merge(
      "HOME" => home, "USERPROFILE" => home,
      "GEM_HOME" => Gem.dir, "GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR),
      "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1", "GIT_CEILING_DIRECTORIES" => sandbox,
      "GIT_AUTHOR_NAME" => "Ada", "GIT_AUTHOR_EMAIL" => "ada@example.invalid",
      "GIT_COMMITTER_NAME" => "Ada", "GIT_COMMITTER_EMAIL" => "ada@example.invalid"
    ).merge(extra)
  end

  # A server that answers "METHOD /path" (without the query) with [status, body]; anything else is a 404.
  # A body that isn't a String is sent as JSON, and a lambda gets the full path.
  def fake_server(routes = {})
    server = FakeRaider.new do |method, path|
      reply = routes["#{method} #{path.split('?').first}"] || [404, {}]
      reply = reply.call(path) if reply.respond_to?(:call)
      status, body = reply
      [status, body.is_a?(String) ? body : JSON.generate(body)]
    end
    (@servers ||= []) << server
    server
  end

  # [stdout, stderr, exit code]. The commands write UTF-8, also on a computer with no language setting,
  # where Ruby would read it as US-ASCII.
  def capture(env, *command)
    out, err, status = Open3.capture3(env, *command, chdir: project)
    [out.force_encoding(Encoding::UTF_8), err.force_encoding(Encoding::UTF_8), status.exitstatus]
  end

  def raider_reporter(*args, env: {}) = capture(clean_env(env), RbConfig.ruby, "-I", LIB, EXE, *args)

  def write(path, content)
    target = File.join(project, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
    target
  end

  # Runs one spec file with the formatter, the way a project's .rspec sets it up.
  def run_suite(source = %(RSpec.describe("Shop") { it("opens") { expect(1).to eq(1) } }\n), env: {}, args: [])
    write("spec/shop_spec.rb", source)
    capture(clean_env(env), RbConfig.ruby, "-I", LIB, Gem.bin_path("rspec-core", "rspec"),
            "--require", "raider_reporter/rspec", "--format", "progress",
            "--format", "RaiderReporter::RSpec::Formatter", *args, "spec/shop_spec.rb")
  end

  def result_file(name) = File.read(File.join(project, "raider-results", name), encoding: Encoding::UTF_8)

  def run_json(name = "run.json") = JSON.parse(result_file(name))

  def git(*args)
    out, status = Open3.capture2e(clean_env, "git", *args, chdir: project)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out.strip
  end

  # The parts of a multipart upload, by name.
  def parts(request)
    boundary = request[:headers]["content-type"][/boundary=(.+)/, 1]
    request[:body].split("--#{boundary}").filter_map do |part|
      head, body = part.split("\r\n\r\n", 2)
      [head[/name="([^"]+)"/, 1], body.delete_suffix("\r\n")] if body
    end.to_h
  end

  def sent(server, method, path)
    server.requests.select { |request| request[:method] == method && request[:path].split("?").first == path }
  end

  def json_bodies(server, method, path) = sent(server, method, path).map { |request| JSON.parse(request[:body]) }
end
