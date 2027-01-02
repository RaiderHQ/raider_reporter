# frozen_string_literal: true

require "stringio"
require "raider_reporter/exec"
require "raider_reporter/cli"

# Exec and the command line with the operating system stood in for: nothing is started.
RSpec.describe RaiderReporter::Exec do
  let(:err) { StringIO.new }
  let(:status) { instance_double(Process::Status, signaled?: false, exitstatus: 1) }
  let(:summary) { { "framework_failures" => 2, "quarantined" => 2, "errors_outside_tests" => 0 } }
  let(:traps) { {} }
  let(:exec) { described_class.new(%w[rspec spec], err: err) }

  before do
    allow(exec).to receive(:trap) do |signal, handler = nil, &block|
      traps[signal] = handler || block
      nil # there was no handler before
    end
    allow(Process).to receive(:kill)
    allow(Process).to receive(:spawn) do |env, *|
      File.write(env.fetch("RAIDER_EXEC_SUMMARY"), JSON.generate(summary))
      4242
    end
    allow(Process).to receive(:wait2).and_return([4242, status])
  end

  it "starts the command without a shell and turns quarantined failures into a pass" do
    expect(exec.run).to eq(0)
    expect(Process).to have_received(:spawn).with(hash_including("RAIDER_EXEC_SUMMARY"), %w[rspec rspec], "spec")
    expect(err.string).to eq("raider-reporter: 2 quarantined failure(s) did not fail the build\n")
    expect(traps).to eq("TERM" => "DEFAULT", "HUP" => "DEFAULT", "INT" => "DEFAULT")
  end

  { "a failure is not quarantined" => { "quarantined" => 1 },
    "something failed outside the tests" => { "errors_outside_tests" => 1 },
    "no failure was counted" => { "framework_failures" => 0, "quarantined" => 0 } }.each do |label, change|
    it "keeps exit 1 when #{label}" do
      summary.merge!(change)

      expect(exec.run).to eq(1)
      expect(err.string).to eq("")
    end
  end

  it "answers 128 plus the signal for a command that was killed" do
    allow(status).to receive_messages(signaled?: true, termsig: 9)

    expect(exec.run).to eq(137)
  end

  it "passes TERM on to the command, also one that arrived while it was starting" do
    allow(Process).to receive(:spawn) do
      traps.fetch("TERM").call
      4242
    end
    allow(Process).to receive(:wait2) do
      traps.fetch("HUP").call
      traps.fetch("INT").call
      [4242, status]
    end

    exec.run

    expect(Process).to have_received(:kill).with("TERM", 4242).ordered
    expect(Process).to have_received(:kill).with("HUP", 4242).ordered
    expect(Process).to have_received(:kill).twice
  end

  it "ignores a signal it can no longer pass on" do
    allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
    allow(Process).to receive(:wait2) do
      traps.fetch("TERM").call
      [4242, status]
    end

    expect(exec.run).to eq(0)
  end

  it "exits 127 when the command cannot be started" do
    allow(Process).to receive(:spawn).and_raise(Errno::ENOENT)

    expect(exec.run).to eq(127)
    expect(err.string).to start_with("[raider_reporter] exec: cannot run rspec: No such file or directory")
  end

  it "keeps the command's code when something goes wrong after it ran" do
    allow(status).to receive(:exitstatus).and_return(3) # not 1, which is what it answers without a code
    allow(RaiderReporter::ExecSummary).to receive(:read).and_raise(IOError, "disk gone")

    expect(exec.run).to eq(3)
    expect(err.string).to eq("[raider_reporter] exec failed: IOError: disk gone\n")
  end

  it "prints its usage and exits 2 without a command" do
    expect(described_class.new([], err: err).run).to eq(2)
    expect(err.string).to start_with("Usage: raider-reporter exec -- <command>")
  end

  it "is given the words after -- by the command line, and none without it" do
    built = instance_double(described_class, run: 5)
    allow(described_class).to receive(:new).and_return(built)

    expect(RaiderReporter::CLI.new(%w[exec -- rspec -t x], err: err).run).to eq(5)
    expect(described_class).to have_received(:new).with(%w[rspec -t x], err: err)
    RaiderReporter::CLI.new(%w[exec rspec], err: err).run
    expect(described_class).to have_received(:new).with([], err: err)
  end

  it "leaves the gate to Gate, and prints its usage for --help" do
    gate = instance_double(RaiderReporter::Gate, run: 2)
    allow(RaiderReporter::Gate).to receive(:new).and_return(gate)
    out = StringIO.new

    expect(RaiderReporter::CLI.new(["gate"], env: {}, out: out, err: err).run).to eq(2)
    expect(RaiderReporter::Gate).to have_received(:new).with(env: {}, out: out, err: err)
    expect(RaiderReporter::CLI.new(%w[gate -h], env: {}, out: out, err: err).run).to eq(0)
    expect(err.string).to eq(RaiderReporter::Gate::USAGE)
  end
end
