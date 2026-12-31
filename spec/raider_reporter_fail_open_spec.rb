# frozen_string_literal: true

require "stringio"
require "raider_reporter"
require "raider_reporter/cli"

# What the README promises when reporting goes wrong, or the network hangs.
RSpec.describe RaiderReporter do
  let(:collector) { instance_double(RaiderReporter::Collector, in_test?: true) }

  before { allow(described_class).to receive_messages(collector: collector, warn: nil) }

  it "gives each step of an upload 30 seconds" do
    allow(Net::HTTP).to receive(:start).and_raise(Net::OpenTimeout)
    config = instance_double(RaiderReporter::Configuration, endpoint: "http://raider.invalid", token: "t")
    payload = instance_double(RaiderReporter::Payload, attachment_entries: [], to_h: {})

    expect(RaiderReporter::Writers::Uploader.new(config).upload(payload).ok).to be(false)
    expect(Net::HTTP).to have_received(:start)
      .with("raider.invalid", 80, use_ssl: false, open_timeout: 30, read_timeout: 30, write_timeout: 30)
  end

  it "exits 0 from comment even when it fails before it knows which CI it is on" do
    env = instance_double(Hash)
    allow(env).to receive(:[]).and_raise(IOError, "no environment")
    err = StringIO.new

    expect(RaiderReporter::CLI.new(["comment"], env: env, err: err).run).to eq(0)
    expect(err.string).to eq("[raider_reporter] comment failed: IOError: no environment\n")
  end

  it "answers false when a file cannot be copied" do
    allow(collector).to receive(:stage).and_raise(Errno::ENOSPC)

    expect(described_class.attach("shot", __FILE__)).to be(false)
    expect(described_class).to have_received(:warn).with(/\Aattach\("shot"\) failed: Errno::ENOSPC/)
  end

  it "answers false when a comparison cannot be recorded" do
    allow(collector).to receive(:compare).and_raise(IOError, "closed")

    result = described_class.comparison(name: "home", status: "passed", baseline: "home.png",
                                        diff_pixels: 0, diff_ratio: 0, threshold: 0, max_diff_pixels: 0)

    expect(result).to be(false)
    expect(described_class).to have_received(:warn).with('comparison("home") failed: IOError: closed')
  end
end
