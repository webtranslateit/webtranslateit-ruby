# frozen_string_literal: true

require_relative 'lib/webtranslateit/sdk/version'

Gem::Specification.new do |spec|
  spec.name = 'webtranslateit-sdk'
  spec.version = WebTranslateIt::SDK::VERSION
  spec.authors = ['WebTranslateIt']
  spec.email = ['support@webtranslateit.com']
  spec.summary = 'Ruby SDK for the WebTranslateIt API v2'
  spec.description = 'Client for the WebTranslateIt REST API v2, generated from its OpenAPI contract, ' \
                     'with typed errors, retries, idempotency keys, pagination, push and sync.'
  spec.homepage = 'https://webtranslateit.com'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.3'
  spec.metadata = {
    'homepage_uri' => spec.homepage,
    'source_code_uri' => 'https://github.com/webtranslateit/webtranslateit-ruby',
    'changelog_uri' => 'https://github.com/webtranslateit/webtranslateit-ruby/blob/main/CHANGELOG.md',
    'rubygems_mfa_required' => 'true'
  }
  spec.files = Dir['lib/**/*.rb', 'lib/**/.openapi-generator/*', 'LICENSE', 'README.md', 'CHANGELOG.md']
  spec.require_paths = ['lib']

  # faraday-multipart and marcel are required unconditionally by the generated api_client.rb.
  spec.add_dependency 'faraday', '>= 2.0', '< 3'
  spec.add_dependency 'faraday-multipart', '~> 1.0'
  spec.add_dependency 'logger'
  spec.add_dependency 'marcel', '~> 1.0'
end
