# frozen_string_literal: true

require "digest"
require_relative "../support/sandbox"

# A real RSpec run that sends what it recorded to a local stand-in for Raider.
RSpec.describe "Sending the results of a test run", :integration do
  include Sandbox

  let(:routes) { { "POST /api/v1/runs" => [201, { "run_id" => 8, "url" => "http://raider.local/runs/8" }] } }
  let(:server) { fake_server(routes) }
  let(:env) { { "RAIDER_TOKEN" => "raider-secret", "RAIDER_ENDPOINT" => server.url } }

  def uploaded
    sent(server, "POST", "/api/v1/runs").map { |request| parts(request) }
  end

  it "sends the run with its token and prints where to read it" do
    routes["POST /api/v1/runs"] = [201, { "run_id" => 8, "url" => "http://raider.local/runs/8",
                                          "build" => { "url" => "http://raider.local/builds/3" } }]

    out, err, code = run_suite(env: env)

    expect([code, err]).to eq([0, "Raider report: http://raider.local/builds/3\n"])
    expect(out).to include("1 example, 0 failures")
    expect(sent(server, "POST", "/api/v1/runs").first[:headers]["authorization"]).to eq("Bearer raider-secret")
    expect(JSON.parse(uploaded.first["payload"])["results"].map { |r| r.values_at("full_name", "status") })
      .to eq([["Shop opens", "passed"]])
  end

  it "sends a test with a non-English name and the exact bytes of its screenshot" do
    _out, err, code = run_suite(<<~'RUBY', env: env)
      RSpec.describe "Panier é" do
        it "montre l'été 🎉" do
          File.binwrite("panier.png", "\x89PNG\r\n\x1A\n".b + (0..255).to_a.pack("C*"))
          RaiderReporter.attach("capture d'écran", "panier.png")
        end
      end
    RUBY

    expect([code, err]).to eq([0, "Raider report: http://raider.local/runs/8\n"])
    payload = JSON.parse(uploaded.fetch(0)["payload"].force_encoding(Encoding::UTF_8))
    result = payload["results"].first
    expect([result["full_name"], result["attachments"].first["name"]]).to eq(["Panier é montre l'été 🎉", "capture d'écran"])
    expect(uploaded.first["att_0"].bytes).to eq([137, 80, 78, 71, 13, 10, 26, 10, *0..255])
  end

  it "counts a pending test apart in the local report" do
    run_suite(%(RSpec.describe("Shop") { it("ships") { pending "no courier"; raise "none" } }\n))

    expect(result_file("index.html")).to include("<summary>Pending (1)</summary>", "Shop ships")
  end

  { "only a run URL" => [{ "run_id" => 8, "url" => "http://raider.local/runs/8", "build" => { "url" => " " } },
                         "Raider report: http://raider.local/runs/8"],
    "only a run id" => [{ "run_id" => 8 }, "Raider report uploaded (run 8)"],
    "no details" => ["not json", "Raider report uploaded"],
    "a list" => ["[]", "Raider report uploaded"] }.each do |label, (reply, line)|
    it "says it uploaded when Raider answers with #{label}" do
      routes["POST /api/v1/runs"] = [201, reply]

      expect(run_suite(env: env)[1]).to eq("#{line}\n")
    end
  end

  { "a long reason that echoes the token" => [[422, "bad\ntoken raider-secret #{'x' * 300}"], "HTTP 422: bad token [REDACTED] #{'x' * 179}"],
    "an HTML error page" => [[500, "<!doctype html><h1>Sorry</h1>"], "HTTP 500: the server returned an HTML error page"],
    "no body" => [[503, ""], "HTTP 503"],
    "a redirect, which would lose the results" => [[301, ""], "HTTP 301"],
    "bytes that are not UTF-8" => [[500, "bad \xFF byte".b], "HTTP 500: bad \uFFFD byte"] }.each do |label, (reply, reason)|
    it "keeps the suite green and the local files when Raider answers with #{label}" do
      routes["POST /api/v1/runs"] = reply

      _out, err, code = run_suite(env: env)

      expect([code, err]).to eq([0, "[raider_reporter] upload failed: #{reason}\n"])
      expect(run_json["results"].size).to eq(1)
    end
  end

  { "nothing is listening" => [->(port) { "http://127.0.0.1:#{port}" }, "Errno::ECONNREFUSED: "],
    "the address has no http://" => [->(port) { "localhost:#{port}" },
                                     "ArgumentError: RAIDER_ENDPOINT must start with http:// or https://\n"] }.each do |label, (endpoint, reason)|
    it "warns and keeps the suite green when #{label}" do
      port = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }

      _out, err, code = run_suite(env: env.merge("RAIDER_ENDPOINT" => endpoint.call(port)))

      expect(code).to eq(0)
      expect(err).to start_with("[raider_reporter] upload failed: #{reason}")
    end
  end

  it "sends nothing without a token" do
    _out, err, code = run_suite(env: env.merge("RAIDER_TOKEN" => " "))

    expect([code, err]).to eq([0, ""])
    expect(server.requests).to be_empty
  end

  it "sends and writes nothing on a dry run" do
    out, _err, code = run_suite(env: env, args: ["--dry-run"])

    expect(code).to eq(0)
    expect(out).to include("1 example, 0 failures")
    expect(server.requests).to be_empty
    expect(File).not_to exist(File.join(project, "raider-results"))
  end

  it "leaves a video that does not fit the upload out, and keeps it on disk", :aggregate_failures do
    _out, err, code = run_suite(<<~RUBY, env: env)
      RSpec.describe "Shop" do
        it "records two long videos" do
          %w[first second].each do |name|
            File.write("\#{name}.webm", name)
            File.truncate("\#{name}.webm", 30 * 1024 * 1024)
            expect(RaiderReporter.attach(name, "\#{name}.webm")).to be(true)
          end
        end
      end
    RUBY

    expect(code).to eq(0), err
    expect(err).to include("not uploading 1 attachment: over the upload budget of 45 MB / 1000 files; " \
                           "they remain in raider-results")
    payload = JSON.parse(uploaded.first["payload"])
    expect(payload["results"].first["attachments"]).to eq([{ "name" => "first", "content_type" => "video/webm", "part" => "att_0" }])
    expect(uploaded.first["att_0"].bytesize).to eq(30 * 1024 * 1024)
    expect(uploaded.first).not_to have_key("att_1")
    expect(Dir.children(File.join(project, "raider-results", "attachments"))).to contain_exactly("0-first.webm", "1-second.webm")
  end

  describe "a failed test with files, comparisons and recorded steps" do
    let(:source) do
      <<~RUBY
        RSpec.describe "Shop" do
          it "checks out" do
            File.write("page shot.png", "PNG")
            RaiderReporter.attach("screenshot", "page shot.png", type: :png)
            File.write("page shot.png", "changed later")
            RaiderReporter.comparison(name: "home", status: "failed", baseline: "baselines/home.png",
                                      diff_pixels: 12, diff_ratio: 0.5, threshold: 0.2, max_diff_pixels: 0,
                                      expected_size: [10, 10], actual_size: [10, 10])
            expect(1).to eq(2)
          end
        end
      RUBY
    end

    def sidecar(sha, ranges = [{ "stepId" => "b", "title" => "Pay", "start" => 7, "end" => 9 },
                               { "stepId" => "a", "title" => "Fill the basket", "start" => 3, "end" => 6 }])
      write(".raider/tests/spec/shop_spec.rb.json",
            JSON.generate("file" => "spec/shop_spec.rb", "stepLines" => { "fileSha256" => sha, "ranges" => ranges }))
    end

    def failed_result
      _out, err, code = run_suite(source, env: env)
      expect(code).to eq(1), err
      [JSON.parse(uploaded.last["payload"])["results"].first, err]
    end

    it "sends the file as it was when attached, the comparison and the step that failed" do
      sidecar(Digest::SHA256.hexdigest(source))

      result, = failed_result

      expect(uploaded.last["att_0"]).to eq("PNG")
      expect(sent(server, "POST", "/api/v1/runs").first[:body]).to include('name="att_0"; filename="page_shot.png"')
      expect(result["comparisons"]).to contain_exactly(include("name" => "home", "status" => "failed", "diff_pixels" => 12))
      expect(result["steps"]).to eq("items" => [{ "id" => "a", "title" => "Fill the basket" }, { "id" => "b", "title" => "Pay" }],
                                    "failed" => 1)
    end

    it "says the failure was outside every step when no step covers its line" do
      sidecar(Digest::SHA256.hexdigest(source), [{ "stepId" => "a", "title" => "Open", "start" => 1, "end" => 2 }])

      expect(failed_result.first["steps"]).to eq("items" => [{ "id" => "a", "title" => "Open" }], "failed" => nil)
    end

    it "sends no steps once the spec file has changed since they were recorded" do
      sidecar("0" * 64)

      result, err = failed_result

      expect(result).not_to have_key("steps")
      expect(err).not_to include("recorded steps")
    end

    { "is not JSON" => "{", "is not an object" => "[]",
      "has no list of ranges" => '{"file":"spec/shop_spec.rb","stepLines":{}}',
      "has a range that ends before it starts" => '{"file":"spec/shop_spec.rb","stepLines":{"fileSha256":"x","ranges":[{"stepId":"a","start":3,"end":2}]}}' }.each do |label, text|
      it "warns and sends the failure without steps when the step file #{label}" do
        write(".raider/tests/spec/shop_spec.rb.json", text)

        result, err = failed_result

        expect(result).not_to have_key("steps")
        expect(result["status"]).to eq("failed")
        expect(err).to include("could not read the recorded steps for spec/shop_spec.rb", "sent without steps")
      end
    end

    it "does not follow a step file that is a symlink" do
      sidecar(Digest::SHA256.hexdigest(source))
      real = File.join(project, ".raider/tests/spec/shop_spec.rb.json")
      File.rename(real, File.join(project, "elsewhere.json"))
      File.symlink(File.join(project, "elsewhere.json"), real)

      result, err = failed_result

      expect(result).not_to have_key("steps")
      expect(err).to include("is a symlink")
    end
  end
end
