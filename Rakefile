# frozen_string_literal: true

require 'rake/testtask'
require 'rubocop/rake_task'

Rake::TestTask.new(:test) do |t|
  t.libs << 'test'
  t.pattern = 'test/**/*_test.rb'
  t.warning = true
end

RuboCop::RakeTask.new(:rubocop)

desc 'Load every file (generated ones included) with warnings treated as errors'
task :load_check do
  sh RbConfig.ruby, '-w', '-Ilib', 'scripts/load_check.rb'
end

task default: %i[rubocop load_check test]
