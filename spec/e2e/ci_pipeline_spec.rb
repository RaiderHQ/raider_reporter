# frozen_string_literal: true

require "raider_reporter/cli"
require_relative "../support/installed_gem"
require_relative "../support/sandbox"

# The installed gem in the steps of a pipeline: the test step, then report, gate and comment.
# A local server stands in for Raider, GitHub and Azure DevOps.
RSpec.describe "The installed gem in a pipeline", :e2e do
  include Sandbox

  let(:pull) { "/contoso/pid/_apis/git/repositories/rid/pullRequests/7" }
  let(:summary) { { "state" => "failed", "markdown" => "#{RaiderReporter::CLI::MARKER}\n**Raider: failed** - 1 failed, 1 passed (1s)", "url" => "http://raider.local/builds/3" } }
  let(:gate) { { "state" => "passed", "rules" => [], "url" => "http://raider.local/builds/3" } }
  let(:routes) do
    { "POST /api/v1/runs" => [201, { "run_id" => 8, "build" => { "url" => "http://raider.local/builds/3" } }],
      "GET /api/v1/builds/summary" => [200, summary],
      "GET /api/v1/builds/gate" => [200, gate],
      "GET #{pull}/threads" => [200, { "value" => [] }],
      "POST #{pull}/threads" => [200, {}],
      "POST #{pull}/statuses" => [200, {}] }
  end
  let(:server) { fake_server(routes) }
  let(:azure) do
    { "TF_BUILD" => "True", "SYSTEM_ACCESSTOKEN" => "az-secret", "SYSTEM_COLLECTIONURI" => "#{server.url}/contoso/",
      "SYSTEM_TEAMPROJECTID" => "pid", "SYSTEM_TEAMPROJECT" => "shop", "BUILD_REPOSITORY_ID" => "rid",
      "BUILD_REPOSITORY_NAME" => "shop", "BUILD_REPOSITORY_PROVIDER" => "TfsGit", "BUILD_REASON" => "PullRequest",
      "BUILD_BUILDID" => "12", "SYSTEM_PULLREQUEST_PULLREQUESTID" => "7",
      "SYSTEM_PULLREQUEST_TARGETBRANCH" => "refs/heads/main", "SYSTEM_PULLREQUEST_SOURCEBRANCH" => "refs/heads/topic",
      "SYSTEM_PULLREQUEST_SOURCECOMMITID" => "abc123", "RAIDER_TOKEN" => "raider-secret", "RAIDER_ENDPOINT" => server.url }
  end

  let(:suite) do
    <<~RUBY
      RSpec.describe "Shop" do
        it "opens" do
          RaiderReporter.comparison(name: "door", status: "passed", baseline: "door.png", diff_pixels: 0,
                                    diff_ratio: 0, threshold: 0.2, max_diff_pixels: 0)
        end

        it "checks out" do
          %w[expected actual diff].each do |kind|
            File.write("\#{kind}.png", kind)
            RaiderReporter.attach("comparison:home:\#{kind}", "\#{kind}.png", type: :image)
          end
          File.write("run.log", "clicked pay")
          RaiderReporter.attach("log", "run.log", type: :text)
          File.write("trace.zip", "zip")
          RaiderReporter.attach("trace", "trace.zip", type: :trace, attempt: 2)
          RaiderReporter.comparison(name: "home", status: "failed", baseline: "home.png", diff_pixels: 1834,
                                    diff_ratio: 0.25, threshold: 0.2, max_diff_pixels: 0)
          expect(1).to eq(2)
        end
      end
    RUBY
  end

  # The installed commands, found the way a shell finds them after `gem install`.
  def installed(env)
    path = [File.join(InstalledGem.dir, "bin"), *Gem.path.map { |dir| File.join(dir, "bin") }, ENV.fetch("PATH")]
    clean_env({ "GEM_HOME" => InstalledGem.dir, "GEM_PATH" => [InstalledGem.dir, *Gem.path].join(File::PATH_SEPARATOR),
                "PATH" => path.join(File::PATH_SEPARATOR) }.merge(env))
  end

  def command(*args, env: azure)
    # Before Bundler's settings are gone: on Ruby 3.2, Gem.path would otherwise forget Bundler's folder for good
    settings = installed(env)
    Bundler.with_unbundled_env { capture(settings, *args) }
  end

  def reporter(*args, env: azure) = command("raider-reporter", *args, env: env)

  def tests(source, env: azure)
    write("spec/shop_spec.rb", source)
    command("rspec", "--require", "raider_reporter/rspec", "--format", "progress",
            "--format", "RaiderReporter::RSpec::Formatter", "spec/shop_spec.rb", env: env)
  end

  it "reports, comments on the pull request and passes the gate from an Azure pipeline", :aggregate_failures do
    _out, err, code = tests(suite)
    expect([code, err]).to eq([1, "Raider report: http://raider.local/builds/3\n"])
    run = JSON.parse(parts(sent(server, "POST", "/api/v1/runs").first)["payload"])["run"]
    expect(run["ci"]["build_key"]).to end_with("/contoso/pid/rid:12:1")
    expect(run["git"]["pr"]["number"]).to eq(7)

    out, err, code = reporter("report")
    page = File.join(project, "raider-results", "index.html")
    expect([out, err, code]).to eq(["#{page}\n", "", 0])
    expect(result_file("index.html")).to include("Azure Pipelines", "1,834 pixels, 25.00%", 'alt="expected"', 'alt="diff"',
                                                 "1 screenshot matched", "Trace, attempt 2 (open in Raider Desktop)", ">log</a>")

    _out, err, code = reporter("comment")
    expect(code).to eq(0)
    expect(err).to start_with("[raider_reporter] PR thread created: ")
    expect(json_bodies(server, "POST", "#{pull}/threads").first["comments"].first["content"]).to eq(summary["markdown"])

    out, err, code = reporter("gate")
    expect([out, err, code]).to eq(["raider-reporter gate: passed\n", "", 0])
    expect(json_bodies(server, "POST", "#{pull}/statuses").map { |s| [s["context"]["name"], s["state"]] })
      .to eq([%w[tests failed], %w[gate pending], %w[gate succeeded]])
  end

  it "lists the failed rules and fails the pull request status when the gate fails" do
    gate.merge!("state" => "failed", "rules" => [{ "rule" => "new_failures", "outcome" => "failed", "detail" => "2 new" },
                                                 { "rule" => "new_flaky", "outcome" => "passed", "detail" => "none" }])

    out, err, code = reporter("gate")

    expect([out, code]).to eq(["", 1])
    expect(err).to eq("raider-reporter gate: failed\n  ✗ new failures: 2 new\n  http://raider.local/builds/3\n")
    expect(json_bodies(server, "POST", "#{pull}/statuses").last)
      .to include("state" => "failed", "description" => "new failures: 2 new", "targetUrl" => "http://raider.local/builds/3")
  end

  it "passes a project without gate rules" do
    gate["state"] = "none"

    expect(reporter("gate")).to eq(["raider-reporter gate: no gate rules for this project\n", "", 0])
  end

  { "the token is rejected" => [[401, {}], "token rejected (HTTP 401)"],
    "the build is unknown" => [[404, {}], "build not found (did the tests upload?)"],
    "the answer makes no sense" => [[200, { "state" => "maybe", "rules" => [] }], "RaiderReporter::GateClient::InvalidResponse: invalid gate response"],
    "Raider stays unavailable" => [[503, {}], "no verdict after 1s (HTTP 503)"] }.each do |label, (reply, reason)|
    it "gives no verdict and clears the pending status when #{label}" do
      routes["GET /api/v1/builds/gate"] = reply

      out, err, code = reporter("gate", env: azure.merge("RAIDER_GATE_TIMEOUT" => "1"))

      expect([out, err, code]).to eq(["", "raider-reporter gate: #{reason}\n", 2])
      expect(json_bodies(server, "POST", "#{pull}/statuses").map { |s| s["state"] }).to eq(%w[pending error])
    end
  end

  it "says which shards it waits for" do
    gate.merge!("state" => "pending", "shards" => { "received" => 1, "expected" => 3 })

    out, err, code = reporter("gate", env: azure.merge("RAIDER_GATE_TIMEOUT" => "1"))

    expect(code).to eq(2)
    expect(out).to eq("raider-reporter gate: waiting for the verdict (build incomplete: 1 of 3 shards)\n")
    expect(err).to eq("raider-reporter gate: no verdict after 1s (build incomplete: 1 of 3 shards)\n")
  end

  it "says it is analysing once every shard is in" do
    gate.merge!("state" => "pending", "shards" => { "received" => 3, "expected" => 3 })

    out, = reporter("gate", env: azure.merge("RAIDER_GATE_TIMEOUT" => "1"))

    expect(out).to eq("raider-reporter gate: waiting for the verdict (analysing results)\n")
  end

  it "keeps the verdict when the status cannot be posted" do
    routes["POST #{pull}/statuses"] = [500, "no"]

    out, err, code = reporter("gate")

    expect([out, code]).to eq(["raider-reporter gate: passed\n", 0])
    expect(err).to include("could not post the raider/gate status")
  end

  { "without a CI build" => [{ "TF_BUILD" => nil }, "no CI build key (run this in GitHub Actions or Azure Pipelines)"],
    "without a token" => [{ "RAIDER_TOKEN" => nil }, "RAIDER_TOKEN and RAIDER_ENDPOINT are required"],
    "with a timeout out of range" => [{ "RAIDER_GATE_TIMEOUT" => "3601" }, "RAIDER_GATE_TIMEOUT must be a whole number of seconds from 1 to 3600"] }.each do |label, (changes, reason)|
    it "refuses to wait #{label}" do
      expect(reporter("gate", env: azure.merge(changes))).to eq(["", "raider-reporter gate: #{reason}\n", 2])
      expect(server.requests).to be_empty
    end
  end

  it "writes a file for each shard and one report of them all" do
    %w[1 2].each do |index|
      tests(%(RSpec.describe("Shard #{index}") { it("runs") {} }\n),
            env: { "RAIDER_SHARD_INDEX" => index, "RAIDER_SHARD_TOTAL" => "2" })
    end

    _out, _err, code = reporter("report", "raider-results", env: {})

    expect(code).to eq(0)
    expect(result_file("index.html")).to include("Shard 1 runs", "Shard 2 runs")
    expect(server.requests).to be_empty
  end

  it "streams live events for the desktop app" do
    events = File.join(project, "events")

    tests(suite, env: { "RAIDER_EVENTS_DIR" => events })

    lines = File.readlines(File.join(events, "worker-1.ndjson")).map { |line| JSON.parse(line) }
    expect(lines.map { |line| line["type"] }).to eq(%w[plan started finished started finished done])
    expect(lines.values_at(2, 4).map { |line| line["status"] }).to eq(%w[passed failed])
  end

  it "says when there is no run to report, and will not overwrite someone else's page" do
    expect(reporter("report", env: {})).to eq(["", "[raider_reporter] no run*.json in #{project}/raider-results\n", 1])

    write("raider-results/run.json", JSON.generate("results" => []))
    page = write("raider-results/index.html", "my own page")
    _out, err, code = reporter("report", env: {})

    expect(code).to eq(1)
    expect(err).to include("report failed: RaiderReporter::Writers::Html::ForeignFile")
    expect(File.read(page)).to eq("my own page")
  end

  it "keeps the command's exit code and says so when it cannot run one" do
    expect(reporter("exec", "--", "ruby", "-e", "exit 3", env: {})[2]).to eq(3)
    _out, err, code = reporter("exec", "--", "no-such-command-here", env: {})
    expect([code, err]).to match([127, include("exec: cannot run no-such-command-here")])
  end
end
