# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "raider_reporter/cli"
require_relative "../support/fake_raider"

# Builds the gem, installs it in a folder of its own and uses it in the example project the way
# the README says. A local HTTP server stands in for Raider and GitHub.
RSpec.describe "The installed gem", :e2e do
  root = File.expand_path("../..", __dir__)
  gems = nil

  # Building and installing once is enough: no example changes the gem
  before(:context) do # rubocop:disable RSpec/BeforeAfterAll
    gems = Dir.mktmpdir("raider-installed")
    package = File.join(gems, "raider_reporter.gem")
    [%W[gem build raider_reporter.gemspec --output #{package}],
     %W[gem install --local --no-document --install-dir #{gems} #{package}]].each do |command|
      out, status = Bundler.with_unbundled_env { Open3.capture2e(*command, chdir: root) }
      raise "#{command.first(2).join(' ')} failed: #{out}" unless status.success?
    end
  end

  after(:context) { FileUtils.rm_rf(gems) } # rubocop:disable RSpec/BeforeAfterAll

  let(:gems_dir) { gems }
  let(:project) { File.realpath(Dir.mktmpdir("raider-project")) }
  let(:results) { File.join(project, "raider-results") }
  let(:quarantined) { [] }
  let(:gate) { { "state" => "passed", "rules" => [], "url" => "#{server.url}/builds/7" } }
  let(:summary) { { "state" => "failed", "markdown" => "#{RaiderReporter::CLI::MARKER}\n**Raider: failed** - 1 failed, 1 passed (1s)", "url" => "#{server.url}/builds/7" } }
  let(:server) do
    FakeRaider.new do |method, path|
      case [method, path.split("?").first]
      when ["GET", "/api/v1/quarantine"] then [200, JSON.generate("quarantined" => quarantined.map { |key| { "test_key" => key } })]
      when ["POST", "/api/v1/runs"] then [201, JSON.generate("run_id" => 1, "build" => { "url" => "#{server.url}/builds/7" })]
      when ["GET", "/api/v1/builds/gate"] then [200, JSON.generate(gate)]
      when ["GET", "/api/v1/builds/summary"] then [200, JSON.generate(summary)]
      when ["GET", "/repos/RaiderHQ/demo/issues/5/comments"] then [200, "[]"]
      when ["POST", "/repos/RaiderHQ/demo/issues/5/comments"] then [201, JSON.generate("html_url" => "#{server.url}/pull/5#comment")]
      when ["POST", "/repos/RaiderHQ/demo/statuses/abc123"] then [201, "{}"]
      else [404, "{}"]
      end
    end
  end

  before do
    FileUtils.cp_r(File.join(root, "examples/rspec_basic/."), project)
    FileUtils.rm_rf([File.join(project, "Gemfile.lock"), results])
    File.write(File.join(project, "Gemfile"), <<~RUBY)
      source "https://rubygems.org"
      gem "raider_reporter", "#{RaiderReporter::VERSION}"
      gem "rspec", "~> 3.13"
    RUBY
    File.write(File.join(project, "event.json"), JSON.generate(
                                                   "pull_request" => { "number" => 5, "base" => { "ref" => "main" }, "head" => { "ref" => "topic", "sha" => "abc123" } }
                                                 ))
    out, err, status = in_project("bundle", "install", "--local", "--quiet")
    raise "bundle install failed: #{out}#{err}" unless status.success?
  end

  after do
    server.close
    FileUtils.rm_rf(project)
  end

  def in_project(*command)
    path = [*Gem.path.map { |folder| File.join(folder, "bin") }, ENV.fetch("PATH")] # rspec's own folder too: CI keeps its gems in vendor/bundle
    env = { "GEM_HOME" => gems_dir, "GEM_PATH" => [gems_dir, *Gem.path].join(File::PATH_SEPARATOR), "PATH" => path.join(File::PATH_SEPARATOR),
            "RAIDER_TOKEN" => "tok", "RAIDER_ENDPOINT" => server.url, "RAIDER_QUARANTINE" => "1", "RAIDER_EVENTS_DIR" => nil,
            "RAIDER_SHARD_INDEX" => nil, "TEST_ENV_NUMBER" => nil, "TF_BUILD" => nil,
            "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => "RaiderHQ/demo", "GITHUB_RUN_ID" => "99", "GITHUB_RUN_ATTEMPT" => "1",
            "GITHUB_JOB" => "tests", "GITHUB_SERVER_URL" => server.url, "GITHUB_API_URL" => server.url, "GITHUB_TOKEN" => "gh",
            "GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => File.join(project, "event.json") }
    Bundler.with_unbundled_env { Open3.capture3(env, *command, chdir: project) }
  end

  def raider_reporter(*args) = in_project("bundle", "exec", "raider-reporter", *args)

  def requests_to(path) = server.requests.select { |request| request[:path].start_with?(path) }

  # The parts of the multipart upload, by name
  def parts(upload)
    boundary = upload[:headers]["content-type"][/boundary=(.+)/, 1]
    upload[:body].split("--#{boundary}").filter_map do |part|
      head, body = part.split("\r\n\r\n", 2)
      [head[/name="([^"]+)"/, 1], body.delete_suffix("\r\n")] if body
    end.to_h
  end

  it "records the project's tests, sends them with their files and keeps the failing exit code" do
    _out, err, status = raider_reporter("exec", "--", "bundle", "exec", "rspec")

    expect([status.exitstatus, err]).to match([1, include("Raider report: #{server.url}/builds/7")])
    upload = requests_to("/api/v1/runs").first
    expect(upload[:headers]["authorization"]).to eq("Bearer tok")
    payload = JSON.parse(parts(upload)["payload"])
    failed = payload["results"].find { |result| result["status"] == "failed" }
    expect(payload["results"].map { |result| [result["full_name"], result["status"]] })
      .to contain_exactly(["Calculator adds", "passed"], ["Calculator demonstrates a failure with an attachment", "failed"], ["Calculator is skipped", "skipped"])
    expect(payload["run"]["ci"]).to include("build_key" => "github_actions:RaiderHQ/demo:99:1")
    expect(parts(upload)[failed["attachments"].first["part"]]).to start_with("Failure captured for Calculator demonstrates")
  end

  it "leaves a report in the project, which report builds again" do
    raider_reporter("exec", "--", "bundle", "exec", "rspec")
    page = File.join(results, "index.html")
    first = File.read(page)
    FileUtils.rm(page)

    out, err, status = raider_reporter("report")

    expect([status.exitstatus, out.strip, err]).to eq([0, page, ""])
    expect(first).to include("Calculator adds")
    expect(File.read(page)).to include("Calculator adds", "1 failed", "1 passed")
    expect(File.read(File.join(results, "junit.xml"))).to include('tests="3" failures="1"')
  end

  context "when the only failure is quarantined" do
    let(:quarantined) { [RaiderReporter.test_key("spec/calculator_spec.rb", "Calculator demonstrates a failure with an attachment")] }

    it "does not fail the build" do
      _out, err, status = raider_reporter("exec", "--", "bundle", "exec", "rspec")

      expect(status.exitstatus).to eq(0), err
      expect(err).to include("1 quarantined failure(s) did not fail the build")
      expect(JSON.parse(File.read(File.join(results, "run.json")))["results"].map { |result| result["status"] }).to include("quarantined")
    end
  end

  it "fails the job and sets the GitHub status when the gate failed" do
    gate.merge!("state" => "failed", "rules" => [{ "rule" => "pass_rate", "outcome" => "failed", "detail" => "50% < 98%" }])

    _out, err, status = raider_reporter("gate")

    expect(status.exitstatus).to eq(1)
    expect(err).to include("pass rate: 50% < 98%")
    statuses = requests_to("/repos/RaiderHQ/demo/statuses/abc123").map { |request| JSON.parse(request[:body]).values_at("context", "state") }
    expect(statuses).to eq([["raider/gate", "pending"], ["raider/gate", "failure"]])
  end

  it "comments on the pull request" do
    _out, err, status = raider_reporter("comment")

    expect(status.exitstatus).to eq(0)
    expect(err).to include("PR comment updated: #{server.url}/pull/5#comment")
    comment = requests_to("/repos/RaiderHQ/demo/issues/5/comments").find { |request| request[:method] == "POST" }
    expect(JSON.parse(comment[:body])["body"]).to eq(summary["markdown"])
    state = JSON.parse(requests_to("/repos/RaiderHQ/demo/statuses/abc123").first[:body])
    expect(state).to include("context" => "raider/tests", "state" => "failure", "description" => "1 failed, 1 passed")
  end
end
