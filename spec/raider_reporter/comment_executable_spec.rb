# frozen_string_literal: true

require "raider_reporter/cli"
require_relative "../support/sandbox"

RSpec.describe "raider-reporter comment (child process)", :integration do
  include Sandbox

  let(:marker) { RaiderReporter::CLI::MARKER }
  let(:markdown) { "#{marker}\n**Raider: failed** - 2 failed, 1 quarantined, 148 passed, 3 skipped (1m 12s)" }
  let(:summary) { { "state" => "failed", "markdown" => markdown, "url" => "http://raider.local/builds/7" } }

  context "on GitHub Actions" do
    let(:comments_path) { "/repos/RaiderHQ/demo/issues/5/comments" }
    let(:status_path) { "/repos/RaiderHQ/demo/statuses/abc123" }
    let(:routes) do
      { "GET /api/v1/builds/summary" => [200, summary],
        "GET #{comments_path}" => [200, []],
        "POST #{comments_path}" => [201, { "html_url" => "http://github.local/c/new" }],
        "PATCH /repos/RaiderHQ/demo/issues/comments/42" => [200, { "html_url" => "http://github.local/c/42" }],
        "POST #{status_path}" => [201, {}] }
    end
    let(:server) { fake_server(routes) }
    let(:env) do
      write("event.json", JSON.generate("pull_request" => { "number" => 5, "base" => { "ref" => "main" },
                                                            "head" => { "ref" => "topic", "sha" => "abc123" } }))
      { "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => "RaiderHQ/demo", "GITHUB_RUN_ID" => "99",
        "GITHUB_RUN_ATTEMPT" => "2", "GITHUB_TOKEN" => "gh-secret", "GITHUB_API_URL" => server.url,
        "GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => File.join(project, "event.json"),
        "RAIDER_TOKEN" => "raider-secret", "RAIDER_ENDPOINT" => "#{server.url}/" }
    end

    def comment(changes = {}) = raider_reporter("comment", env: env.merge(changes))

    def comment_of(body, type: "Bot", id: 42) = { "id" => id, "body" => body, "user" => { "type" => type } }

    it "asks Raider for this build, posts its Markdown and sets the commit status", :aggregate_failures do
      expect(comment).to eq(["", "[raider_reporter] PR comment updated: http://github.local/c/new\n", 0])

      asked = sent(server, "GET", "/api/v1/builds/summary").fetch(0)
      expect(asked[:path]).to eq("/api/v1/builds/summary?build_key=github_actions%3ARaiderHQ%2Fdemo%3A99%3A2")
      expect(asked[:headers]["authorization"]).to eq("Bearer raider-secret")
      expect(json_bodies(server, "POST", comments_path)).to eq([{ "body" => markdown }])
      expect(sent(server, "POST", comments_path).first[:headers]["authorization"]).to eq("Bearer gh-secret")
      expect(json_bodies(server, "POST", status_path))
        .to eq([{ "state" => "failure", "target_url" => "http://raider.local/builds/7", "context" => "raider/tests",
                  "description" => "2 failed, 1 quarantined, 148 passed, 3 skipped" }])
    end

    it "updates the bot's own comment, found on the second page, and leaves other people's alone" do
      first = [comment_of("#{marker} copied by a person", type: "User", id: 1), comment_of("unrelated", id: 2)] +
              Array.new(98) { |i| comment_of("chat", id: 100 + i) }
      routes["GET #{comments_path}"] = ->(path) { [200, path.end_with?("page=1") ? first : [comment_of("#{marker}\nold")]] }

      expect(comment[1]).to eq("[raider_reporter] PR comment updated: http://github.local/c/42\n")
      expect(json_bodies(server, "PATCH", "/repos/RaiderHQ/demo/issues/comments/42")).to eq([{ "body" => markdown }])
      expect(sent(server, "POST", comments_path)).to be_empty
      expect(sent(server, "GET", comments_path).map { |r| r[:path][/page=\d+\z/] }).to eq(%w[page=1 page=2])
    end

    it "stops looking after ten full pages and posts a new comment" do
      routes["GET #{comments_path}"] = [200, Array.new(100) { |i| comment_of("chat", id: i) }]

      expect(comment[2]).to eq(0)
      expect(sent(server, "GET", comments_path).size).to eq(10)
      expect(sent(server, "POST", comments_path).size).to eq(1)
    end

    { "passed" => ["success", "Raider: tests passed"], "incomplete" => ["pending", "Raider: build incomplete"],
      "brand-new" => ["pending", "Raider: build incomplete"] }.each do |state, (github_state, description)|
      it "sets #{github_state} for a #{state} build whose summary has no counts" do
        summary.merge!("state" => state, "markdown" => "#{marker}\nNothing to count")

        expect(comment[2]).to eq(0)
        expect(json_bodies(server, "POST", status_path).map { |s| s.values_at("state", "description") })
          .to eq([[github_state, description]])
      end
    end

    it "counts pending tests in the status description" do
      summary["markdown"] = "#{marker}\n**Raider: passed** - 3 pending, 9 passed (4s)"

      comment

      expect(json_bodies(server, "POST", status_path).first["description"]).to eq("3 pending, 9 passed")
    end

    { "a token that cannot write" => [[403, {}], "skipped: token cannot write to this PR"],
      "a repository it cannot see" => [[404, {}], "skipped: token cannot write to this PR"],
      "a server error that echoes the token" => [[500, "boom gh-secret"], "comment failed: RaiderReporter::Comment::GithubClient::Error: HTTP 500: boom [REDACTED]"],
      "a page that is not JSON" => [[200, "<html>"], "comment failed: RaiderReporter::Comment::GithubClient::Error: GitHub returned invalid JSON"],
      "an answer that is not a list" => [[200, {}], "comment failed: RaiderReporter::Comment::GithubClient::Error: unexpected comments response"] }.each do |label, (reply, notice)|
      it "exits 0 with a notice and posts nothing for #{label}" do
        routes["GET #{comments_path}"] = reply

        expect(comment).to eq(["", "[raider_reporter] #{notice}\n", 0])
        expect(server.requests.map { |r| r[:method] }).to eq(%w[GET GET])
      end
    end

    it "sets no status when GitHub does not confirm the comment" do
      routes["POST #{comments_path}"] = [201, {}]

      expect(comment[1]).to include("GitHub response had no html_url")
      expect(sent(server, "POST", status_path)).to be_empty
    end

    it "names a GITHUB_API_URL it cannot use" do
      expect(comment("GITHUB_API_URL" => "github.local")[1]).to include("GITHUB_API_URL must start with http:// or https://")
    end

    it "says which connection failed when GitHub is unreachable" do
      closed = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }

      _out, err, code = comment("GITHUB_API_URL" => "http://127.0.0.1:#{closed}")

      expect(code).to eq(0)
      expect(err).to start_with("[raider_reporter] comment failed: RaiderReporter::Comment::GithubClient::Error: Errno::ECONNREFUSED")
    end

    { "an unknown token" => [[401, {}], "HTTP 401: unauthorized (check RAIDER_TOKEN)"],
      "a build Raider does not have" => [[404, {}], "HTTP 404: build not found for this project"],
      "a server error that echoes the token" => [[500, "down raider-secret"], "HTTP 500: down [REDACTED]"],
      "a page that is not JSON" => [[200, "<html>"], "invalid summary response (not JSON)"],
      "a summary without Markdown" => [[200, { "state" => "passed", "url" => "x" }], "invalid summary response"] }.each do |label, (reply, reason)|
      it "leaves GitHub alone when Raider answers with #{label}" do
        routes["GET /api/v1/builds/summary"] = reply

        expect(comment).to eq(["", "[raider_reporter] summary unavailable: #{reason}\n", 0])
        expect(server.requests.size).to eq(1)
      end
    end

    it "names a RAIDER_ENDPOINT it cannot use" do
      expect(comment("RAIDER_ENDPOINT" => "raider.local")[1])
        .to eq("[raider_reporter] summary unavailable: ArgumentError: endpoint must start with http:// or https://\n")
    end

    it "does nothing without a run id to identify the build" do
      expect(comment("GITHUB_RUN_ID" => nil)[1]).to eq("[raider_reporter] skipped: could not determine the build key\n")
      expect(server.requests).to be_empty
    end

    it "does nothing and names what is missing" do
      expect(comment("GITHUB_TOKEN" => "", "RAIDER_TOKEN" => nil))
        .to eq(["", "[raider_reporter] skipped: missing GITHUB_TOKEN, RAIDER_TOKEN\n", 0])
      expect(server.requests).to be_empty
    end
  end

  context "on Azure Pipelines" do
    let(:pull) { "/contoso/pid/_apis/git/repositories/rid/pullRequests/7" }
    let(:routes) do
      { "GET /api/v1/builds/summary" => [200, summary],
        "GET #{pull}/threads" => [200, { "value" => [] }],
        "POST #{pull}/threads" => [200, {}],
        "PATCH #{pull}/threads/3/comments/1" => [200, {}],
        "PATCH #{pull}/threads/3" => [200, {}],
        "POST #{pull}/statuses" => [200, {}] }
    end
    let(:server) { fake_server(routes) }
    let(:env) do
      { "TF_BUILD" => "True", "SYSTEM_ACCESSTOKEN" => "az-secret", "SYSTEM_COLLECTIONURI" => "#{server.url}/contoso/",
        "SYSTEM_TEAMPROJECTID" => "pid", "SYSTEM_TEAMPROJECT" => "Web Shop", "BUILD_REPOSITORY_ID" => "rid",
        "BUILD_REPOSITORY_NAME" => "shop", "BUILD_REPOSITORY_PROVIDER" => "TfsGit", "BUILD_REASON" => "PullRequest",
        "BUILD_BUILDID" => "12", "SYSTEM_PULLREQUEST_PULLREQUESTID" => "7",
        "SYSTEM_PULLREQUEST_TARGETBRANCH" => "refs/heads/main", "SYSTEM_PULLREQUEST_SOURCEBRANCH" => "refs/heads/topic",
        "SYSTEM_PULLREQUEST_SOURCECOMMITID" => "abc123", "RAIDER_TOKEN" => "raider-secret", "RAIDER_ENDPOINT" => server.url }
    end

    def comment(changes = {}) = raider_reporter("comment", env: env.merge(changes))

    def thread(content, id: 3, deleted: false, tagged: true)
      { "id" => id, "properties" => tagged ? { "Raider.BuildComment" => { "$value" => 1 } } : {},
        "comments" => [{ "id" => 1, "content" => content, "isDeleted" => deleted }] }
    end

    it "opens a tagged thread on the pull request and sets the raider/tests status", :aggregate_failures do
      pr_url = "#{server.url}/contoso/Web%20Shop/_git/shop/pullrequest/7"

      expect(comment).to eq(["", "[raider_reporter] PR thread created: #{pr_url}\n", 0])

      key = "azure_pipelines:#{server.url.delete_prefix('http://')}/contoso/pid/rid:12:1"
      expect(sent(server, "GET", "/api/v1/builds/summary").first[:path]).to end_with("build_key=#{CGI.escape(key)}")
      posted = sent(server, "POST", "#{pull}/threads").fetch(0)
      expect(posted[:path]).to end_with("?api-version=7.1")
      expect(posted[:headers]["authorization"]).to eq("Bearer az-secret")
      expect(JSON.parse(posted[:body]))
        .to eq("comments" => [{ "parentCommentId" => 0, "content" => markdown, "commentType" => 1 }], "status" => "active",
               "properties" => { "Raider.BuildComment" => { "$type" => "System.Int32", "$value" => 1 } })
      expect(json_bodies(server, "POST", "#{pull}/statuses"))
        .to eq([{ "state" => "failed", "description" => "2 failed, 1 quarantined, 148 passed, 3 skipped",
                  "targetUrl" => "http://raider.local/builds/7", "context" => { "genre" => "raider", "name" => "tests" } }])
    end

    it "updates its own thread and closes it once the build passed" do
      summary["state"] = "passed"
      others = [thread("#{marker} no tag", id: 1, tagged: false), thread("#{marker} deleted", id: 2, deleted: true),
                { "id" => 4, "properties" => { "Raider.BuildComment" => {} } }]
      routes["GET #{pull}/threads"] = [200, { "value" => others + [thread("#{marker}\nold")] }]

      expect(comment[1]).to start_with("[raider_reporter] PR thread updated: ")
      expect(json_bodies(server, "PATCH", "#{pull}/threads/3/comments/1")).to eq([{ "content" => markdown }])
      expect(json_bodies(server, "PATCH", "#{pull}/threads/3")).to eq([{ "status" => "closed" }])
      expect(sent(server, "POST", "#{pull}/threads")).to be_empty
      expect(json_bodies(server, "POST", "#{pull}/statuses").first["state"]).to eq("succeeded")
    end

    it "keeps the thread open and the status pending for an unfinished build" do
      summary["state"] = "incomplete"

      comment

      expect(json_bodies(server, "POST", "#{pull}/threads").first["status"]).to eq("active")
      expect(json_bodies(server, "POST", "#{pull}/statuses").first["state"]).to eq("pending")
    end

    [401, 403, 404].each do |code|
      it "names the identity to grant when Azure answers #{code}" do
        routes["GET #{pull}/threads"] = [code, {}]

        expect(comment).to eq(["", "[raider_reporter] skipped: the build service cannot write to this PR — grant " \
                                   "\"Contribute to pull requests\" to \"Web Shop Build Service (contoso)\"\n", 0])
      end
    end

    { "a server error that echoes the token" => [[500, "boom az-secret"], "HTTP 500: boom [REDACTED]"],
      "a page that is not JSON" => [[200, "<html>"], "Azure DevOps returned invalid JSON"],
      "an answer without a list" => [[200, {}], "unexpected threads response"] }.each do |label, (reply, reason)|
      it "exits 0 with a notice for #{label}" do
        routes["GET #{pull}/threads"] = reply

        expect(comment).to eq(["", "[raider_reporter] comment failed: RaiderReporter::Comment::AzureClient::Error: #{reason}\n", 0])
        expect(sent(server, "POST", "#{pull}/threads")).to be_empty
      end
    end

    it "says which connection failed when Azure is unreachable" do
      closed = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }

      _out, err, code = comment("SYSTEM_COLLECTIONURI" => "http://127.0.0.1:#{closed}/contoso/")

      expect(code).to eq(0)
      expect(err).to start_with("[raider_reporter] comment failed: RaiderReporter::Comment::AzureClient::Error: Errno::ECONNREFUSED")
    end

    it "names a collection URI it cannot use" do
      expect(comment("SYSTEM_COLLECTIONURI" => "contoso")[1]).to include("Azure DevOps URL must start with http:// or https://")
    end

    it "leaves Azure alone when Raider has no summary" do
      routes["GET /api/v1/builds/summary"] = [404, {}]

      expect(comment[1]).to eq("[raider_reporter] summary unavailable: HTTP 404: build not found for this project\n")
      expect(server.requests.size).to eq(1)
    end

    it "explains how to map the access token when Azure left the macro in place" do
      expect(comment("SYSTEM_ACCESSTOKEN" => "$(System.AccessToken)"))
        .to eq(["", "[raider_reporter] skipped: missing SYSTEM_ACCESSTOKEN; map it with env: SYSTEM_ACCESSTOKEN: $(System.AccessToken)\n", 0])
      expect(server.requests).to be_empty
    end

    { "a push build" => { "BUILD_REASON" => "IndividualCI" },
      "a repository hosted on GitHub" => { "BUILD_REPOSITORY_PROVIDER" => "GitHub" },
      "a pull request without a number" => { "SYSTEM_PULLREQUEST_PULLREQUESTID" => nil } }.each do |label, changes|
      it "skips #{label}" do
        expect(comment(changes)[1]).to eq("[raider_reporter] skipped: not an Azure Repos pull request\n")
        expect(server.requests).to be_empty
      end
    end

    it "does nothing without a build id to identify the build" do
      expect(comment("BUILD_BUILDID" => nil)[1]).to eq("[raider_reporter] skipped: could not determine the build key\n")
      expect(server.requests).to be_empty
    end
  end

  it "does nothing outside GitHub Actions and Azure Pipelines" do
    expect(raider_reporter("comment")).to eq(["", "[raider_reporter] skipped: unsupported CI\n", 0])
  end

  [[], ["--help"], ["comment", "--help"], ["comment", "-h"], ["report", "--help"], ["report", "-h"], ["bogus"]].each do |args|
    it "prints the usage of every command and exits 0 for #{args.inspect}" do
      out, err, code = raider_reporter(*args)

      expect([out, code]).to eq(["", 0])
      expect(err).to include("Usage: raider-reporter exec", "Usage: raider-reporter gate",
                             "Usage: raider-reporter report [dir]", "Usage: raider-reporter comment")
    end
  end

  %w[--help -h].each do |flag|
    it "prints only the gate usage for gate #{flag}" do
      out, err, code = raider_reporter("gate", flag)

      expect([out, code]).to eq(["", 0])
      expect(err).to start_with("Usage: raider-reporter gate\n")
      expect(err).not_to include("raider-reporter comment")
    end
  end
end
