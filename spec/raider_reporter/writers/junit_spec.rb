# frozen_string_literal: true

require "open3"
require "rexml/document"
require "raider_reporter/writers/junit"

RSpec.describe RaiderReporter::Writers::Junit do
  let(:dir) { Dir.mktmpdir }
  let(:config) { RaiderReporter::Configuration.new({}).tap { |c| c.output_dir = dir } }

  after { FileUtils.rm_rf(dir) }

  def result(status: "passed", **fields)
    RaiderReporter::TestResult.new(
      identifier: "i", full_name: "Login works", file_path: "spec/web/login_spec.rb", line_number: 7, status: status,
      duration_ms: 1234, attempts: 1, tags: [], failure: nil, attachments: [], **fields
    )
  end

  def failure(message, backtrace: ["spec/web/login_spec.rb:9:in 'x'"])
    RaiderReporter::Failure.new(message: message, exception_class: "RuntimeError", backtrace: backtrace)
  end

  def write(*results, shard: nil, **options)
    run = RaiderReporter::Run.new(client_run_id: "u", started_at: Time.utc(2026, 12, 27, 10), finished_at: Time.now.utc,
                                  ci: nil, git: nil, environment: {}, results: results, shard: shard)
    described_class.new(config).write(RaiderReporter::Payload.new(run), **options)
  end

  def parse(path) = REXML::Document.new(File.read(path)).root

  it "writes one suite per spec file with counts and times" do
    root = parse(write(result, result(status: "failed", failure: failure("boom")),
                       result(status: "skipped", file_path: "spec/cart_spec.rb"),
                       result(status: "pending", file_path: "spec/cart_spec.rb")))

    expect(root.attributes.to_h { |k, v| [k, v.to_s] })
      .to include("tests" => "4", "failures" => "1", "errors" => "0", "skipped" => "2", "time" => "4.936")
    login, cart = root.elements.to_a("testsuite")
    expect(login.attributes["name"]).to eq("spec/web/login_spec.rb")
    expect(login.attributes["timestamp"]).to eq("2026-12-27T10:00:00Z")
    expect(cart.attributes["skipped"]).to eq("2")
    test = login.elements["testcase"]
    expect([test.attributes["name"], test.attributes["classname"], test.attributes["file"], test.attributes["line"],
            test.attributes["time"]])
      .to eq(["Login works", "spec.web.login_spec", "spec/web/login_spec.rb", "7", "1.234"])
    expect(test.elements.to_a).to be_empty
  end

  it "puts the first line in the message and the whole error in the body" do
    node = parse(write(result(status: "failed", failure: failure("\n  expected: 1\n  got: 2"))))
           .elements["testsuite/testcase/failure"]

    expect(node.attributes["message"]).to eq("expected: 1")
    expect(node.attributes["type"]).to eq("RuntimeError")
    expect(node.text).to include("got: 2", "spec/web/login_spec.rb:9")
  end

  it "reports a quarantined failure as skipped, so it does not fail the CI test tab" do
    root = parse(write(result(status: "quarantined", failure: failure("boom"))))

    expect(root.attributes["failures"]).to eq("0")
    expect(root.elements["testsuite/testcase/skipped"].attributes["message"]).to eq("Quarantined: boom")
  end

  it "stays valid XML with markup, control characters, colour codes and bad encoding" do
    nasty = "\e[31m<b>\"a\" & 'b'</b>\e[0m ]]> \u0000\u0008\uFFFE \xFF caf\u00e9 \u{1F600}\ttab"
    path = write(result(status: "failed", full_name: "n <x> & \"y\"\nz", failure: failure(nasty)))
    test = parse(path).elements["testsuite/testcase"]

    expect(test.attributes["name"]).to eq("n <x> & \"y\"\nz")
    expect(test.elements["failure"].text).to include("<b>\"a\" & 'b'</b> ]]> ??? ? caf\u00e9 \u{1F600}\ttab")
    _out, error, status = Open3.capture3("xmllint", "--noout", path)
    expect(status).to be_success, error
  rescue Errno::ENOENT
    skip "xmllint is not installed"
  end

  it "adds an error when RSpec reported errors outside of tests" do
    root = parse(write(errors_outside_tests: 2))

    expect([root.attributes["tests"], root.attributes["errors"]]).to eq(%w[1 1])
    expect(root.elements["testsuite/testcase/error"].attributes["message"]).to start_with("Something went wrong outside of tests")
  end

  it "writes one file per shard" do
    expect(write(result, shard: { "index" => 3, "total" => 4, "label" => "x" })).to end_with("/junit-3.xml")
  end

  it "replaces its own file but never a user's" do
    2.times { write(result) }
    mine = File.join(dir, "junit.xml")
    File.write(mine, "<testsuites/>")

    expect { write(result) }.to raise_error(described_class::NotOurs, /left as it is/)
    expect(File.read(mine)).to eq("<testsuites/>")
  end

  it "recognises and replaces its own file after its line endings changed" do
    path = write(result)
    File.binwrite(path, File.binread(path).gsub("\n", "\r\n"))

    write(result(status: "failed"))

    expect(parse(path).attributes["failures"]).to eq("1")
  end

  it "keeps the previous report and no temp file when the write fails" do
    path = write(result)
    before = File.binread(path)
    allow(File).to receive(:rename).and_raise(Errno::ENOSPC)

    expect { write(result(status: "failed")) }.to raise_error(Errno::ENOSPC)
    expect(File.binread(path)).to eq(before)
    expect(Dir.children(dir)).to eq(["junit.xml"])
  end

  it "does not write through a dangling symlink" do
    target = File.join(dir, "elsewhere.xml")
    File.symlink(target, File.join(dir, "junit.xml"))

    expect { write(result) }.to raise_error(described_class::NotOurs)
    expect(File).not_to exist(target)
  end

  it "writes non-ASCII names whatever the default encodings are" do
    script = "require 'raider_reporter'; Encoding.default_internal = 'UTF-8'; Encoding.default_external = 'US-ASCII'; " \
             "c = RaiderReporter::Configuration.new({}); c.output_dir = ARGV[0]; " \
             "r = RaiderReporter::TestResult.new(identifier: 'i', full_name: \"caf\\u00e9\", file_path: 'a.rb', " \
             "line_number: 1, status: 'passed', duration_ms: 1, attempts: 1, tags: [], failure: nil, attachments: []); " \
             "run = RaiderReporter::Run.new(client_run_id: 'u', started_at: Time.now, finished_at: Time.now, ci: nil, " \
             "git: nil, environment: {}, results: [r], shard: nil); " \
             "RaiderReporter::Writers::Junit.new(c).write(RaiderReporter::Payload.new(run))"
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script, dir)

    expect(status).to be_success, output
    expect(File.read(File.join(dir, "junit.xml"), encoding: "UTF-8")).to include("caf\u00e9")
  end

  describe "a real RSpec run" do
    def rspec(spec, *args, setup: "")
      File.write(File.join(dir, "a_spec.rb"), spec)
      File.write(File.join(dir, "setup.rb"), "require 'raider_reporter/rspec'\n#{setup}")
      lib = File.expand_path("../../../lib", __dir__)
      env = { "RAIDER_TOKEN" => nil, "RAIDER_ENDPOINT" => nil, "TEST_ENV_NUMBER" => nil, "RAIDER_SHARD_INDEX" => nil }
      Open3.capture3(env, RbConfig.ruby, "-I", lib, "-S", "rspec", "-r", "./setup.rb", "--format",
                     "RaiderReporter::RSpec::Formatter", *args, "a_spec.rb", chdir: dir)
    end

    let(:report) { File.join(dir, "raider-results", "junit.xml") }

    it "writes junit.xml next to run.json" do
      out = rspec("RSpec.describe('A') { it('ok') {}; it('bad') { raise 'boom' } }")

      expect(File).to exist(report), out.join
      expect(parse(report).attributes["failures"]).to eq("1")
    end

    it "is not green when the spec file does not load" do
      rspec("raise 'broken file'")

      expect(parse(report).attributes["errors"]).to eq("1")
    end

    it "writes nothing when turned off, and nothing on a dry run" do
      rspec("RSpec.describe('A') { it('ok') {} }", setup: "RaiderReporter.configure { |c| c.junit_report = false }")
      rspec("RSpec.describe('A') { it('ok') {} }", "--dry-run")

      expect(File).not_to exist(report)
    end
  end
end
