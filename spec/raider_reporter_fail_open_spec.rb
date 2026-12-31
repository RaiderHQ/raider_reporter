# frozen_string_literal: true

require "raider_reporter"

# The README promises that attach and comparison warn and return false, never raise.
RSpec.describe RaiderReporter do
  let(:collector) { instance_double(RaiderReporter::Collector, in_test?: true) }

  before { allow(described_class).to receive_messages(collector: collector, warn: nil) }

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
