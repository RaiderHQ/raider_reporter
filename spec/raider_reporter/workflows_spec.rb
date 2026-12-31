# frozen_string_literal: true

require "spec_helper"
require "yaml"

RSpec.describe "GitHub workflows" do
  root = File.expand_path("../..", __dir__)
  files = Dir[File.join(root, ".github/workflows/*.{yml,yaml}")]
  release = YAML.safe_load_file(File.join(root, ".github/workflows/release.yml"))
  jobs = release.fetch("jobs")

  def steps(job) = job.fetch("steps")

  def runs?(job, command) = steps(job).any? { |step| step["run"].to_s.include?(command) }

  def uses?(job, action) = steps(job).any? { |step| step["uses"].to_s.start_with?("#{action}@") }

  files.each do |file|
    it "pins every action in #{File.basename(file)} to a commit, with its version in a comment" do
      loose = File.readlines(file).grep(/^\s*(?:- )?uses:/)
                  .grep_v(%r{uses: [\w.\-/]+@\h{40} # v\d+(?:\.\d+)*$})
      expect(loose.map(&:strip)).to be_empty
    end
  end

  # Looked up in each action's own repository on 2026-12-31
  commits = {
    "actions/checkout" => "11d5960a326750d5838078e36cf38b85af677262 # v4.4.0",
    "google/osv-scanner-action/osv-scanner-action" => "b1d267aea5211fa648d9d442fa64b90dbdcbdd36 # v2.7.0",
    "ruby/setup-ruby" => "34b365e1e32b15356c6b9ac5c747c8bcfc9ffd5b # v1.353.0",
    "rubygems/release-gem" => "2654a0fe0dc39725c07fe84d7fe863a084f2424e # v1.5.0"
  }

  it "uses the commit of the version each action had before" do
    used = files.flat_map { |file| File.read(file).scan(/uses: ([^@\s]+)@(.+)$/) }.uniq
    expect(used.to_h { |action, ref| [action, ref.strip] }).to eq(commits)
    expect(used.size).to eq(commits.size)
  end

  describe "the release" do
    test_job = jobs.values.find { |job| job["steps"].any? { |step| step["run"].to_s.include?("rspec") } }
    publish = jobs.values.find { |job| job["steps"].any? { |step| step["uses"].to_s.include?("release-gem") } }

    it "gives no rights to a job that doesn't ask for them" do
      expect(release["permissions"]).to eq({})
    end

    it "runs the tests in a job that can only read the repository" do
      expect(test_job["permissions"]).to eq("contents" => "read")
      expect(uses?(test_job, "rubygems/release-gem")).to be(false)
      checkout = steps(test_job).find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
      expect(checkout.dig("with", "persist-credentials")).to be(false)
    end

    it "publishes only after the tests pass" do
      expect(Array(publish["needs"])).to include(jobs.key(test_job))
      expect(publish["if"].to_s).not_to match(/always|failure|cancelled/)
      expect(runs?(publish, "rspec")).to be(false)
    end

    it "uses no saved gems, and installs them itself before publishing" do
      actions = steps(publish).map { |step| step["uses"].to_s }
      expect(actions.grep(/cache/)).to be_empty
      expect(steps(publish).filter_map { |step| step.dig("with", "bundler-cache") }).to all(be(false))
      expect(runs?(publish, "bundle install")).to be(true)
    end

    it "publishes through trusted publishing, without a stored password" do
      expect(publish["permissions"]).to eq("id-token" => "write", "contents" => "write")
      expect(publish.dig("environment", "name")).to eq("rubygems.org")
      expect(File.read(File.join(root, ".github/workflows/release.yml"))).not_to match(/secrets\.|API_KEY/i)
    end
  end
end
