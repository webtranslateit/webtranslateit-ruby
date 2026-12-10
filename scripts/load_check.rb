# frozen_string_literal: true

# Ruby has no compile step, so this is the "type check" of the generated code: load the gem and
# then every file under lib/ with `ruby -w`, and fail on any warning.
#
# One known exception: the generator declares `attr_accessor :x` and then defines `x=` itself in
# every model, which `-w` reports as "method redefined" (about 250 times). The generated code is
# never edited by hand, so that single warning, and only from generated files, is tolerated.
Warning[:deprecated] = true
$warnings = []
module Warning
  GENERATOR_NOISE = %r{/sdk/generated/.*method redefined; discarding old}

  def self.warn(message, category: nil)
    $warnings << message unless GENERATOR_NOISE.match?(message)
  end
end

root = File.expand_path('..', __dir__)
require 'webtranslateit/sdk'
files = Dir[File.join(root, 'lib/**/*.rb')]
files.each { |file| require file }

api_classes = WebTranslateIt::SDK::Generated.constants.grep(/Api\z/)
abort 'no generated API classes found' if api_classes.empty?

unless $warnings.empty?
  $stderr.print $warnings.uniq.join
  abort "#{$warnings.uniq.size} Ruby warning(s)"
end
puts "ok: #{files.size} files loaded, #{api_classes.size} API classes, no warnings"
