# frozen_string_literal: true

require 'test_helper'
require 'stringio'

class OptionsTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK
  PROJECTS = "#{BASE}/projects".freeze

  def projects_ok = json(200, { data: [], has_more: false, next_cursor: nil })

  def new_client(**) = SDK::Client.new(token: 'wti_secret', sleeper: ->(s) { @sleeps << s }, **)

  def captured_log(**)
    io = StringIO.new
    client = new_client(logger: Logger.new(io), **)
    yield client
    io.string
  end

  def test_user_agent_suffix_is_appended
    stub = stub_request(:get, PROJECTS).with(headers: { 'User-Agent' => "webtranslateit-ruby/#{SDK::VERSION} wti/4.0.0" })
                                       .to_return(projects_ok)

    new_client(user_agent: 'wti/4.0.0').projects.list_projects

    assert_requested stub
  end

  def test_debug_logs_request_status_timing_and_headers_without_the_token
    stub_request(:get,
                 PROJECTS).to_return(json(200, { data: [], has_more: false, next_cursor: nil }, 'X-Request-Id' => 'r1'))

    log = captured_log(debug: true) { |client| client.projects.list_projects }

    assert_match(/--> GET #{Regexp.escape(PROJECTS)}/, log)
    assert_match(/<-- 200 GET .* \(\d+ ms\)/, log)
    assert_match(/X-Request-Id: r1/i, log)
    assert_match(/Authorization: \[REDACTED\]/i, log)
    refute_includes log, 'wti_secret'
  end

  def test_debug_logs_raw_requests_too_and_connection_failures
    stub_request(:get, %r{/content}).to_return(status: 200, body: 'x')
    log = captured_log(debug: true) { |client| client.download(1, 2, 'fr') }

    assert_match(%r{--> GET .*/content}, log)
    refute_includes log, 'wti_secret'

    stub_request(:get, PROJECTS).to_timeout
    log = captured_log(debug: true, max_retries: 0) do |client|
      assert_raises(SDK::ConnectionError) { client.projects.list_projects }
    end

    assert_match(/<-- .*\(\d+ ms\)/, log)
  end

  def test_nothing_is_logged_without_debug
    stub_request(:get, PROJECTS).to_return(projects_ok)

    assert_empty(captured_log { |client| client.projects.list_projects })
  end

  def test_on_retry_is_called_before_each_sleep
    stub_request(:get, PROJECTS).to_return(json(429, error_body('rate_limited'), 'Retry-After' => '2'), projects_ok)
    calls = []

    new_client(on_retry: ->(attempt:, wait:, error:) { calls << [attempt, wait.round, error.class, @sleeps.size] })
      .projects.list_projects

    assert_equal [[1, 2, SDK::RateLimitError, 0]], calls # called before the sleep happened
    assert_equal 1, @sleeps.size
  end

  def test_proxy_option_is_used
    client = new_client(proxy: 'http://proxy.example:3128')

    assert_equal 'proxy.example', client.transport.send(:connection_regular).proxy.uri.host
    assert_equal 3128, client.transport.send(:connection_regular).proxy.uri.port
  end

  def test_proxy_environment_variables_are_honoured
    with_env('https_proxy' => 'http://envproxy.example:8080', 'HTTPS_PROXY' => nil, 'no_proxy' => nil, 'NO_PROXY' => nil) do
      proxy = new_client.transport.send(:connection_regular).proxy

      assert_equal 'envproxy.example', proxy&.uri&.host
    end
  end

  def test_no_proxy_without_configuration
    with_env('https_proxy' => nil, 'HTTPS_PROXY' => nil, 'http_proxy' => nil, 'HTTP_PROXY' => nil) do
      assert_nil new_client.transport.send(:connection_regular).proxy
    end
  end

  private

  def with_env(vars)
    saved = vars.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end
end
