# frozen_string_literal: true

require_relative "../support/sandbox"

# What a real run records about its CI build, commit and shard, read from the run.json it writes.
RSpec.describe "CI detection in a test run", :integration do
  include Sandbox

  def repository(branch: "work")
    git("init", "--quiet", "--initial-branch=#{branch}")
    write("readme", "shop")
    git("add", "readme")
    git("commit", "--quiet", "-m", "Open the shop")
    git("rev-parse", "HEAD")
  end

  # main with a merge commit on top, the way GitHub checks out a pull request.
  def merge_checkout
    repository(branch: "main")
    git("checkout", "--quiet", "-b", "topic")
    git("commit", "--quiet", "--allow-empty", "-m", "Add a basket")
    git("checkout", "--quiet", "main")
    git("merge", "--quiet", "--no-ff", "topic", "-m", "Merge abc into def")
    git("rev-parse", "HEAD")
  end

  def event(data)
    write("event.json", data.is_a?(String) ? data : JSON.generate(data))
  end

  def recorded(env = {}, file = "run.json")
    _out, err, code = run_suite(env: env)
    expect(code).to eq(0), err
    run_json(file)["run"]
  end

  context "without CI" do
    it "records the local branch and commit and no CI build" do
      sha = repository

      run = recorded

      expect(run["git"]).to eq("branch" => "work", "commit_sha" => sha, "commit_message" => "Open the shop")
      expect(run).not_to have_key("ci")
      expect(run).not_to have_key("shard")
    end

    it "records no branch on a detached checkout" do
      sha = repository
      git("checkout", "--quiet", "--detach")

      expect(recorded["git"]).to eq("commit_sha" => sha, "commit_message" => "Open the shop")
    end

    it "records nothing about git outside a repository" do
      expect(recorded).not_to have_key("git")
    end

    it "still records the run on a computer without git" do
      expect(recorded({ "PATH" => home })).not_to have_key("git")
    end
  end

  context "on GitHub Actions" do
    let(:env) do
      { "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => "RaiderHQ/demo", "GITHUB_RUN_ID" => "99",
        "GITHUB_SERVER_URL" => "https://github.example", "GITHUB_JOB" => "tests" }
    end

    it "records the build of a push, with attempt 1 when GitHub gives none" do
      repository
      path = event("repository" => { "default_branch" => "trunk" })

      run = recorded(env.merge("GITHUB_REF_NAME" => "release/2.0", "GITHUB_SHA" => "f" * 40,
                               "GITHUB_EVENT_NAME" => "push", "GITHUB_EVENT_PATH" => path))

      expect(run["ci"]).to eq("provider" => "github_actions", "build_id" => "99", "attempt" => "1", "job" => "tests",
                              "build_url" => "https://github.example/RaiderHQ/demo/actions/runs/99",
                              "build_key" => "github_actions:RaiderHQ/demo:99:1", "repository" => "RaiderHQ/demo")
      expect(run["git"]).to eq("branch" => "release/2.0", "commit_sha" => "f" * 40, "commit_message" => "Open the shop",
                               "default_branch" => "trunk")
    end

    it "leaves out what it cannot know without a repository name" do
      run = recorded(env.merge("GITHUB_REPOSITORY" => nil, "GITHUB_RUN_ATTEMPT" => "3"))

      expect(run["ci"]).to eq("provider" => "github_actions", "build_id" => "99", "attempt" => "3", "job" => "tests")
    end

    it "sends no repository name when it is empty" do
      run = recorded(env.merge("GITHUB_REPOSITORY" => ""))

      expect(run["ci"]["provider"]).to eq("github_actions")
      expect(run["ci"]).not_to have_key("repository")
    end

    %w[pull_request pull_request_target].each do |name|
      it "records the head of a #{name} and the author's commit message, not the merge commit's" do
        merge_checkout
        path = event("number" => 5, "pull_request" => { "base" => { "ref" => "main" },
                                                        "head" => { "ref" => "topic", "sha" => "abc123" } })

        git_info = recorded(env.merge("GITHUB_EVENT_NAME" => name, "GITHUB_EVENT_PATH" => path,
                                      "GITHUB_HEAD_REF" => "feature/basket", "GITHUB_SHA" => "merge-sha"))["git"]

        expect(git_info).to eq("branch" => "feature/basket", "commit_sha" => "abc123", "commit_message" => "Add a basket",
                               "pr" => { "number" => 5, "base_branch" => "main", "head_branch" => "topic",
                                         "head_sha" => "abc123", "url" => "https://github.example/RaiderHQ/demo/pull/5" })
      end
    end

    it "uses the merge commit's message when the pull request's last commit has none" do
      merge_checkout
      git("checkout", "--quiet", "topic")
      git("commit", "--quiet", "--allow-empty", "--allow-empty-message", "-m", "")
      git("checkout", "--quiet", "main")
      git("merge", "--quiet", "--no-ff", "topic", "-m", "Merge the unnamed work")
      path = event("pull_request" => { "number" => 5, "base" => { "ref" => "main" },
                                       "head" => { "ref" => "topic", "sha" => "abc123" } })

      git_info = recorded(env.merge("GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => path))["git"]

      expect(git_info["commit_message"]).to eq("Merge the unnamed work")
    end

    it "uses the checked out commit's message when a pull request is checked out at its head" do
      repository
      path = event("pull_request" => { "number" => 5, "base" => { "ref" => "main" },
                                       "head" => { "ref" => "topic", "sha" => "abc123" } })

      git_info = recorded(env.merge("GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => path,
                                    "GITHUB_SERVER_URL" => nil))["git"]

      expect(git_info["commit_message"]).to eq("Open the shop")
      expect(git_info["pr"]).not_to have_key("url")
    end

    head = { "ref" => "topic", "sha" => "abc123" }
    { "no pull request" => {},
      "no number" => { "pull_request" => { "base" => { "ref" => "main" }, "head" => head } },
      "number 0" => { "pull_request" => { "number" => 0, "base" => { "ref" => "main" }, "head" => head } },
      "no base branch" => { "pull_request" => { "number" => 5, "head" => head } },
      "a head that is not an object" => { "pull_request" => { "number" => 5, "base" => { "ref" => "main" }, "head" => 3 } },
      "a list instead of an object" => "[1]", "broken JSON" => "{" }.each do |label, data|
      it "records no pull request for an event with #{label}" do
        path = event(data)

        run = recorded(env.merge("GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => path, "GITHUB_SHA" => "s1"))

        expect(run["git"]).to eq("commit_sha" => "s1")
      end
    end
  end

  context "on Azure Pipelines" do
    let(:env) do
      { "TF_BUILD" => "True", "SYSTEM_COLLECTIONURI" => "https://dev.azure.example/contoso",
        "SYSTEM_TEAMPROJECT" => "Web Shop", "SYSTEM_TEAMPROJECTID" => "pid", "BUILD_REPOSITORY_ID" => "rid",
        "BUILD_REPOSITORY_NAME" => "shop", "BUILD_BUILDID" => "12", "SYSTEM_STAGEATTEMPT" => "2",
        "SYSTEM_JOBDISPLAYNAME" => "Run tests" }
    end
    let(:pull_request) do
      { "BUILD_REASON" => "PullRequest", "BUILD_REPOSITORY_PROVIDER" => "TfsGit",
        "SYSTEM_PULLREQUEST_PULLREQUESTID" => "7", "SYSTEM_PULLREQUEST_TARGETBRANCH" => "refs/heads/main",
        "SYSTEM_PULLREQUEST_SOURCEBRANCH" => "refs/heads/feature/basket", "SYSTEM_PULLREQUEST_SOURCECOMMITID" => "abc123" }
    end

    it "records the build and its pull request" do
      merge_checkout

      run = recorded(env.merge(pull_request))

      expect(run["ci"]).to eq("provider" => "azure_pipelines", "build_id" => "12", "attempt" => "2", "job" => "Run tests",
                              "build_url" => "https://dev.azure.example/contoso/Web%20Shop/_build/results?buildId=12",
                              "build_key" => "azure_pipelines:dev.azure.example/contoso/pid/rid:12:2",
                              "repository" => "Web Shop/shop")
      expect(run["git"]).to eq("branch" => "feature/basket", "commit_sha" => "abc123", "commit_message" => "Add a basket",
                               "pr" => { "number" => 7, "base_branch" => "main", "head_branch" => "feature/basket",
                                         "head_sha" => "abc123",
                                         "url" => "https://dev.azure.example/contoso/Web%20Shop/_git/shop/pullrequest/7" })
    end

    it "records the source branch and version of a push build" do
      repository

      run = recorded(env.merge("BUILD_SOURCEBRANCH" => "refs/heads/release", "BUILD_SOURCEVERSION" => "e" * 40))

      expect(run["git"]).to eq("branch" => "release", "commit_sha" => "e" * 40, "commit_message" => "Open the shop")
    end

    it "asks git when the build is of a tag" do
      sha = repository

      run = recorded(env.merge("BUILD_SOURCEBRANCH" => "refs/tags/v1"))

      expect(run["git"].values_at("branch", "commit_sha")).to eq(["work", sha])
    end

    it "takes a variable Azure did not expand as missing" do
      run = recorded(env.merge("SYSTEM_TEAMPROJECT" => "$(System.TeamProject)", "SYSTEM_STAGEATTEMPT" => nil))

      expect(run["ci"].keys).to contain_exactly("provider", "build_id", "attempt", "job", "build_key")
      expect(run["ci"]["attempt"]).to eq("1")
    end

    it "is not Azure when the job also says it is GitHub Actions" do
      run = recorded(env.merge("GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "1"))

      expect(run["ci"]["provider"]).to eq("github_actions")
    end
  end

  describe "shards" do
    let(:azure) { { "TF_BUILD" => "True", "SYSTEM_TOTALJOBSINPHASE" => "3", "SYSTEM_JOBPOSITIONINPHASE" => "2" } }

    { "RAIDER_SHARD_INDEX" => [{ "RAIDER_SHARD_INDEX" => "2", "RAIDER_SHARD_TOTAL" => "4" }, 2, 4, "local#2"],
      "parallel_tests' first process" => [{ "TEST_ENV_NUMBER" => "", "PARALLEL_TEST_GROUPS" => "2" }, 1, 2, "local#1"],
      "parallel_tests' second process" => [{ "TEST_ENV_NUMBER" => "2", "PARALLEL_TEST_GROUPS" => "2" }, 2, 2, "local#2"],
      "a matrix leg that runs parallel_tests" => [{ "RAIDER_SHARD_INDEX" => "2", "RAIDER_SHARD_TOTAL" => "2",
                                                    "TEST_ENV_NUMBER" => "", "PARALLEL_TEST_GROUPS" => "2" }, 3, 4, "local#2.1"] }.each do |label, (env, index, total, name)|
      it "writes the files of shard #{index} for #{label}" do
        shard = recorded(env, "run-#{index}.json")["shard"]

        expect(shard).to eq("index" => index, "total" => total, "label" => name)
        expect(Dir.children(File.join(project, "raider-results"))).to include("junit-#{index}.xml", "attachments-#{index}")
      end
    end

    it "numbers Azure's parallel jobs" do
      expect(recorded(azure.merge("SYSTEM_JOBDISPLAYNAME" => "ui"), "run-2.json")["shard"])
        .to eq("index" => 2, "total" => 3, "label" => "ui#2")
    end

    it "does not shard Azure's only job" do
      expect(recorded(azure.merge("SYSTEM_TOTALJOBSINPHASE" => "1", "SYSTEM_JOBPOSITIONINPHASE" => "1"))).not_to have_key("shard")
    end

    it "ignores a shard number that is not a positive number" do
      expect(recorded({ "RAIDER_SHARD_INDEX" => "0", "TEST_ENV_NUMBER" => "x" })).not_to have_key("shard")
    end
  end
end
