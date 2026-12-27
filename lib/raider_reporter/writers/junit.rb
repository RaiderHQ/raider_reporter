# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "../text"

module RaiderReporter
  module Writers
    # Writes junit.xml (junit-<n>.xml when sharded) next to run.json, for CI tools that read JUnit XML
    # (Azure Pipelines, GitLab, Jenkins). One testsuite per spec file.
    class Junit
      MARKER = "<!-- raider_reporter junit -->"
      HEADER = %(<?xml version="1.0" encoding="UTF-8"?>\n#{MARKER}\n).freeze
      MAX_MESSAGE_ATTRIBUTE = 500
      OUTSIDE_SUITE = "Errors outside of tests"
      COLOR = /\e\[[0-9;]*m/
      # What XML 1.0 allows; anything else makes the whole file unreadable.
      INVALID = /[^\t\n\r\u0020-\uD7FF\uE000-\uFFFD\u{10000}-\u{10FFFF}]/
      ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;",
                  "\n" => "&#10;", "\r" => "&#13;", "\t" => "&#9;" }.freeze

      class NotOurs < StandardError; end

      # True only for a file this writer made, so a user's own junit.xml is never replaced or removed.
      def self.ours?(path)
        File.file?(path) && File.binread(path, 200).to_s.include?(MARKER)
      rescue SystemCallError
        false
      end

      def initialize(config)
        @config = config
      end

      # errors_outside_tests: what RSpec counted outside examples (load errors, an early stop). They have no
      # example, but a report without them would look green.
      def write(payload, errors_outside_tests: 0)
        dir = File.expand_path(@config.output_dir)
        path = File.join(dir, payload.junit_file)
        if (File.exist?(path) || File.symlink?(path)) && !self.class.ours?(path)
          raise NotOurs, "#{path} was not written by raider_reporter; left as it is"
        end

        FileUtils.mkdir_p(dir)
        replace(path, render(payload.run, errors_outside_tests))
        path
      end

      private

      # A rename, so an interrupted write never leaves half a report. Binary, so Windows keeps the bytes as they are.
      def replace(path, xml)
        tmp = "#{path}.tmp-#{Process.pid}"
        File.binwrite(tmp, xml)
        File.rename(tmp, path)
      ensure
        FileUtils.rm_f(tmp)
      end

      def render(run, outside)
        results = run.results
        suites = results.group_by(&:file_path).map { |file, tests| suite(file, tests, run) }
        suites << outside_suite if outside.positive?
        attributes = attrs(name: "RSpec", **counts(results, errors: outside), time: seconds(results.sum(&:duration_ms)))
        "#{HEADER}<testsuites#{attributes}>\n#{suites.join}</testsuites>\n"
      end

      def suite(file, tests, run)
        attributes = attrs(name: file, **counts(tests), time: seconds(tests.sum(&:duration_ms)),
                           timestamp: run.started_at&.utc&.iso8601)
        "  <testsuite#{attributes}>\n#{tests.map { |test| testcase(test) }.join}  </testsuite>\n"
      end

      def outside_suite
        message = "Something went wrong outside of tests, such as a file that did not load or a run that stopped " \
                  "early. See the job log."
        "  <testsuite#{attrs(name: OUTSIDE_SUITE, tests: 1, failures: 0, errors: 1, skipped: 0, time: '0.000')}>\n" \
          "    <testcase#{attrs(name: OUTSIDE_SUITE, classname: 'RSpec', time: '0.000')}>\n" \
          "      <error#{attrs(message: message)}/>\n    </testcase>\n  </testsuite>\n"
      end

      def counts(tests, errors: 0)
        extra = errors.positive? ? 1 : 0
        failed = tests.count { |test| test.status == "failed" }
        passed = tests.count { |test| test.status == "passed" }
        { tests: tests.length + extra, failures: failed, errors: extra, skipped: tests.length - failed - passed }
      end

      def testcase(test)
        attributes = attrs(name: test.full_name, classname: classname(test.file_path), file: test.file_path,
                           line: test.line_number, time: seconds(test.duration_ms))
        body = outcome(test)
        body ? "    <testcase#{attributes}>\n#{body}    </testcase>\n" : "    <testcase#{attributes}/>\n"
      end

      def outcome(test)
        case test.status
        when "passed" then nil
        when "failed" then failure(test.failure)
        when "quarantined"
          "      <skipped#{attrs(message: "Quarantined: #{first_line(test.failure&.message)}")}/>\n"
        else "      <skipped/>\n"
        end
      end

      def failure(failure)
        return "      <failure/>\n" unless failure

        details = [failure.message, *failure.backtrace].join("\n")
        attributes = attrs(message: first_line(failure.message), type: failure.exception_class)
        "      <failure#{attributes}>#{text(details)}</failure>\n"
      end

      # spec/login_spec.rb -> spec.login_spec, the dotted form CI tools group by
      def classname(file) = file.to_s.delete_suffix(".rb").delete_prefix("/").tr("/", ".")

      def seconds(milliseconds) = format("%.3f", milliseconds / 1000.0)

      def first_line(message)
        clean(message).each_line.map(&:strip).find { |line| !line.empty? }.to_s[0, MAX_MESSAGE_ATTRIBUTE]
      end

      def attrs(pairs)
        pairs.compact.map { |name, value| %( #{name}="#{clean(value).gsub(/[&<>"\n\r\t]/, ESCAPES)}") }.join
      end

      def text(value) = clean(value).gsub(/[&<>\r]/, ESCAPES)

      def clean(value) = Text.utf8(value).gsub(COLOR, "").gsub(INVALID, "?")
    end
  end
end
