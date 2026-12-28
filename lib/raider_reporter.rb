# frozen_string_literal: true

require "time"
require "rbconfig"
require_relative "raider_reporter/version"
require_relative "raider_reporter/text"
require_relative "raider_reporter/models"
require_relative "raider_reporter/app_frame"
require_relative "raider_reporter/payload"
require_relative "raider_reporter/failed_steps"
require_relative "raider_reporter/configuration"
require_relative "raider_reporter/quarantine"
require_relative "raider_reporter/exec_summary"
require_relative "raider_reporter/content_types"
require_relative "raider_reporter/collector"
require_relative "raider_reporter/writers/local"
require_relative "raider_reporter/writers/html"
require_relative "raider_reporter/writers/junit"
require_relative "raider_reporter/ci_detector"
require_relative "raider_reporter/shard_detector"
require_relative "raider_reporter/event_stream"
require_relative "raider_reporter/writers/uploader"
require_relative "raider_reporter/comment/summary_client"
require_relative "raider_reporter/comment/github_client"
require_relative "raider_reporter/comment/azure_client"

module RaiderReporter
  class << self
    attr_reader :collector, :project_root, :event_stream

    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield configuration
    end

    def reset!
      @collector&.cleanup
      @event_stream&.close
      @event_stream = nil
      @configuration = nil
      @collector = nil
      @project_root = nil
      @quarantined_keys = nil
    end

    def start_collector!
      @project_root = Dir.pwd
      @event_stream&.close
      @event_stream = EventStream.open(warn: ->(message) { warn(message) })
      @collector = Collector.new(
        max_attachment_bytes: configuration.max_attachment_bytes,
        max_video_bytes: configuration.max_video_bytes,
        max_trace_bytes: configuration.max_trace_bytes,
        warn: ->(message) { warn(message) },
        quarantine: -> { quarantined_keys }
      )
    end

    # Fetched once per process, at the first run start (spec §4.2).
    def quarantined_keys
      @quarantined_keys ||= Quarantine.load(configuration, warn: ->(message) { warn(message) })
    end

    # attempt: the try of the test that produced the file, for attachments kept per attempt (traces).
    def attach(name, path, type: nil, attempt: nil)
      unless collector&.in_test?
        warn("attach(#{name.inspect}) called outside a running example; ignored")
        return false
      end
      unless File.file?(path.to_s)
        warn("attach(#{name.inspect}): file #{path} not found; ignored")
        return false
      end

      content_type = ContentTypes.resolve(type, path)
      limit = configuration.attachment_limit(content_type)
      if File.size(path.to_s) > limit
        warn("attach(#{name.inspect}): file #{path} is larger than #{limit} bytes; ignored")
        return false
      end

      collector.attach(Attachment.new(name: name.to_s, source_path: collector.stage(path.to_s),
                                      content_type: content_type, attempt: attempt))
    rescue StandardError => e
      warn("attach(#{name.inspect}) failed: #{e.class}: #{e.message}")
      false
    end

    COMPARISON_NAME = %r{\A[A-Za-z0-9_\-]+(/[A-Za-z0-9_\-]+)*\z}
    COMPARISON_NAME_MAX = 100
    COMPARISON_BASELINE_MAX = 300

    # Records one screenshot comparison for the running example. Images go in separately with attach, named
    # comparison:<name>:expected|actual|diff. Warns and returns false, never raises.
    def comparison(name: nil, status: nil, baseline: nil, diff_pixels: nil, diff_ratio: nil, threshold: nil,
                   max_diff_pixels: nil, max_diff_ratio: nil, expected_size: nil, actual_size: nil)
      unless collector&.in_test?
        warn("comparison(#{name.inspect}) called outside a running example; ignored")
        return false
      end

      problem = comparison_problem(name, status, baseline, [diff_pixels, diff_ratio, threshold, max_diff_pixels],
                                   max_diff_ratio, [expected_size, actual_size])
      if problem
        warn("comparison(#{name.inspect}): #{problem}; ignored")
        return false
      end

      collector.compare(Comparison.new(name: name, status: status, baseline: baseline.to_s, diff_pixels: diff_pixels,
                                       diff_ratio: diff_ratio, threshold: threshold, max_diff_pixels: max_diff_pixels,
                                       max_diff_ratio: max_diff_ratio, expected_size: expected_size,
                                       actual_size: actual_size))
    rescue StandardError => e
      warn("comparison(#{name.inspect}) failed: #{e.class}: #{e.message}")
      false
    end

    def warn(message)
      # $stderr.puts, not Kernel.warn: -W0 must not silence reporting problems.
      $stderr.puts("[raider_reporter] #{message}")
    end

    def finish!(output = $stderr)
      return nil if dry_run?

      write_exec_summary

      detector = CiDetector.new
      ci = detector.ci
      shard = ShardDetector.new(job: ci&.fetch("job", nil)).shard
      run = with_failed_steps(collector.finish_run(ci: ci, git: detector.git, environment: default_environment,
                                                   shard: shard))
      payload = Payload.new(run)
      begin
        Writers::Local.new(configuration).write(payload)
      rescue StandardError => e
        warn("could not write #{configuration.output_dir}: #{e.class}: #{e.message}")
      end
      write_junit_report(payload)
      write_html_report
      return nil unless configuration.upload?

      result = Writers::Uploader.new(configuration).upload(payload)
      if result.ok
        output.puts(success_line(result))
      else
        warn("upload failed: #{result.error}")
      end
      nil
    ensure
      collector&.cleanup
    end

    private

    def comparison_problem(name, status, baseline, numbers, max_diff_ratio, sizes)
      if !name.is_a?(String) || name.length > COMPARISON_NAME_MAX || !name.match?(COMPARISON_NAME)
        return "invalid name"
      end
      return "status must be one of #{COMPARISON_STATUSES.join(', ')}" unless COMPARISON_STATUSES.include?(status)
      unless baseline.is_a?(String) && !baseline.empty? && baseline.length <= COMPARISON_BASELINE_MAX
        return "baseline must be a string of 1 to #{COMPARISON_BASELINE_MAX} characters"
      end
      return "counts and thresholds must be finite numbers >= 0" unless ([max_diff_ratio].compact + numbers).all? do |n|
        n.is_a?(Numeric) && n.to_f.finite? && n >= 0
      end
      return "sizes must be nil or [width, height]" unless sizes.all? { |size| size.nil? || valid_size?(size) }

      nil
    end

    def valid_size?(size)
      size.is_a?(Array) && size.length == 2 && size.all? { |n| n.is_a?(Integer) && n >= 0 }
    end

    # First, so a later reporting problem cannot lose it. A failure here only means
    # no summary, and exec then keeps the command's exit code.
    def write_exec_summary
      path = configuration.exec_summary_path
      counts = collector&.framework_counts
      return if path.nil? || counts.nil?

      ExecSummary.write(path, framework_failures: counts[:failures], quarantined: collector.quarantined_count,
                              errors_outside_tests: counts[:errors_outside_tests])
    rescue StandardError => e
      warn("could not write the exec summary: #{e.class}: #{e.message}")
    end

    # Recorded steps for failed tests; a problem here only means no steps.
    def with_failed_steps(run)
      FailedSteps.apply(run, root: project_root || Dir.pwd, warn: ->(message) { warn(message) })
    rescue StandardError => e
      warn("could not add the recorded steps: #{e.class}: #{e.message}")
      run
    end

    def write_junit_report(payload)
      return unless configuration.junit_report

      outside = collector&.framework_counts&.fetch(:errors_outside_tests) || 0
      Writers::Junit.new(configuration).write(payload, errors_outside_tests: outside)
    rescue StandardError => e
      warn("JUnit report failed: #{e.class}: #{e.message}")
    end

    def write_html_report
      return unless configuration.html_report

      Writers::Html.new.write(configuration.output_dir)
    rescue StandardError => e
      warn("HTML report failed: #{e.class}: #{e.message}")
    end

    def success_line(result)
      link = result.build_url || result.url
      return "Raider report: #{link}" if link
      return "Raider report uploaded (run #{result.run_id})" if result.run_id

      "Raider report uploaded"
    end

    # `rspec --dry-run` reports every example as passed without running it.
    def dry_run?
      defined?(::RSpec.configuration) && ::RSpec.configuration.respond_to?(:dry_run?) &&
        ::RSpec.configuration.dry_run?
    end

    def default_environment
      { "ruby" => RUBY_VERSION, "os" => RbConfig::CONFIG["host_os"] }
        .merge((configuration.environment || {}).transform_keys(&:to_s))
    end
  end
end
