# frozen_string_literal: true

require 'logger'
require 'pathname'
require 'webtranslateit/sdk/version'
require 'webtranslateit/sdk/generated'
require 'webtranslateit/sdk/errors'
require 'webtranslateit/sdk/transport'
require 'webtranslateit/sdk/sync'
require 'webtranslateit/sdk/import_waits'
require 'webtranslateit/sdk/operations'
require 'webtranslateit/sdk/client'

# Ruby SDK for the WebTranslateIt API v2. Start with WebTranslateIt::SDK::Client.
module WebTranslateIt
  module SDK
    # Shortcut for Client.new.
    def self.new(**) = Client.new(**)
  end
end
