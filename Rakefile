# frozen_string_literal: true

require "bundler/gem_tasks"
require "rspec/core/rake_task"

RSpec::Core::RakeTask.new(:spec)

desc "Specs that stay in this process"
RSpec::Core::RakeTask.new(:unit) { |task| task.rspec_opts = "--tag ~integration --tag ~e2e" }

desc "Specs that start the real executable or a real RSpec run, tagged :integration"
RSpec::Core::RakeTask.new(:integration) { |task| task.rspec_opts = "--tag integration" }

desc "Specs that build and install the gem and use it in a project, tagged :e2e"
RSpec::Core::RakeTask.new(:e2e) { |task| task.rspec_opts = "--tag e2e" }

task default: :spec
