# frozen_string_literal: true

require 'test_helper'

class ErrorsAndRetriesTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK

  def segment_create
    SDK::Generated::SegmentCreate.new(key: 'greeting', source_text: 'Hello')
  end

  def test_status_codes_map_to_typed_errors
    {
      400 => SDK::InvalidRequestError, 422 => SDK::InvalidRequestError, 401 => SDK::AuthenticationError,
      402 => SDK::PaymentRequiredError, 403 => SDK::PermissionDeniedError, 404 => SDK::NotFoundError,
      409 => SDK::ConflictError, 412 => SDK::ConflictError, 413 => SDK::PayloadTooLargeError, 500 => SDK::ServerError
    }.each do |status, klass|
      WebMock.reset!
      stub_request(:get, "#{BASE}/projects").to_return(json(status, error_body('not_found', message: 'gone')))

      error = assert_raises(klass) { @client.projects.list_projects }

      assert_equal status, error.status
      assert_equal 'gone', error.message
      assert_kind_of SDK::ApiError, error
    end
  end

  def test_error_carries_the_body_fields
    details = [{ code: 'import_in_progress', message: 'busy', field: 'x', import_id: 42 }]
    stub_request(:get, "#{BASE}/projects").to_return(json(409, error_body('import_in_progress', details: details)))

    error = assert_raises(SDK::ConflictError) { @client.projects.list_projects }

    assert_equal 'import_in_progress', error.code
    assert_equal 'invalid_request_error', error.type
    assert_equal 'req_1', error.request_id
    assert_equal 42, error.details.first.import_id
    assert_equal 'x', error.details.first.field
  end

  def test_non_json_error_body_still_maps_by_status
    stub_request(:get, "#{BASE}/projects").to_return(status: 404, body: '<html>nope</html>')

    error = assert_raises(SDK::NotFoundError) { @client.projects.list_projects }

    assert_equal 404, error.status
    assert_nil error.code
  end

  def test_generated_error_never_leaks
    stub_request(:get, "#{BASE}/projects").to_return(json(418, error_body('conflict')))

    error = assert_raises(SDK::ApiError) { @client.projects.list_projects }

    refute_kind_of SDK::Generated::ApiError, error
  end

  def test_429_waits_for_retry_after_then_succeeds
    stub_request(:get, "#{BASE}/projects").to_return(
      json(429, error_body('rate_limited'), 'Retry-After' => '3'), json(200, { data: [], has_more: false })
    )

    @client.projects.list_projects

    assert_equal 1, @sleeps.size
    assert_operator @sleeps.first, :>=, 3
    assert_operator @sleeps.first, :<, 4
  end

  def test_429_gives_up_after_five_attempts
    stub = stub_request(:get, "#{BASE}/projects").to_return(json(429, error_body('rate_limited'), 'Retry-After' => '1'))

    error = assert_raises(SDK::RateLimitError) { @client.projects.list_projects }

    assert_equal 1.0, error.retry_after
    assert_requested stub, times: 5
  end

  def test_503_on_get_is_retried_with_backoff
    stub_request(:get, "#{BASE}/projects").to_return(
      json(503, error_body('service_unavailable')), json(503, error_body('service_unavailable')),
      json(200, { data: [], has_more: false })
    )

    @client.projects.list_projects

    assert_equal 2, @sleeps.size
    assert_operator @sleeps[1], :>, 0
  end

  def test_503_on_post_retries_with_the_same_idempotency_key
    keys = []
    stub_request(:post, "#{BASE}/projects/1/segments").to_return do |request|
      keys << request.headers['Idempotency-Key']
      keys.size < 3 ? json(503, error_body('service_unavailable')) : json(201, segment_body(9))
    end

    segment = @client.segments.create_segment(1, segment_create)

    assert_equal 9, segment.id
    assert_equal 3, keys.size
    assert_equal 1, keys.uniq.size
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, keys.first)
  end

  def test_caller_supplied_idempotency_key_is_kept
    stub = stub_request(:post, "#{BASE}/projects/1/segments").with(headers: { 'Idempotency-Key' => 'mine' })
                                                             .to_return(json(201, segment_body(9)))

    @client.segments.create_segment(1, segment_create, idempotency_key: 'mine')

    assert_requested stub
  end

  def test_503_on_post_without_a_key_is_not_retried
    stub = stub_request(:post, "#{BASE}/projects/1/anything").to_return(json(503, error_body('service_unavailable')))

    assert_raises(SDK::ServerError) do
      @client.transport.request(:post, '/projects/1/anything', body: '{}', idempotency_key: false)
    end
    assert_requested stub, times: 1
    assert_empty @sleeps
    assert_not_requested(:post, /anything/, headers: { 'Idempotency-Key' => /.+/ })
  end

  def test_429_on_post_without_a_key_is_still_retried
    stub_request(:post, "#{BASE}/projects/1/anything").to_return(json(429, error_body('rate_limited')), json(200, {}))

    @client.transport.request(:post, '/projects/1/anything', body: '{}', idempotency_key: false)

    assert_equal 1, @sleeps.size
  end

  def test_4xx_other_than_429_is_never_retried
    [409, 404, 422].each do |status|
      WebMock.reset!
      stub = stub_request(:get, "#{BASE}/projects").to_return(json(status, error_body('conflict')))

      assert_raises(SDK::ApiError) { @client.projects.list_projects }
      assert_requested stub, times: 1
    end
    assert_empty @sleeps
  end

  def test_500_is_not_retried
    stub = stub_request(:get, "#{BASE}/projects").to_return(json(500, error_body('internal_error')))

    assert_raises(SDK::ServerError) { @client.projects.list_projects }
    assert_requested stub, times: 1
  end

  def test_connection_errors_retry_on_get_and_surface_as_connection_error
    stub = stub_request(:get, "#{BASE}/projects").to_raise(Faraday::ConnectionFailed.new('refused'))

    assert_raises(SDK::ConnectionError) { @client.projects.list_projects }
    assert_requested stub, times: 5
  end

  def test_connection_errors_on_unkeyed_post_are_not_retried
    stub = stub_request(:post, "#{BASE}/x").to_timeout

    assert_raises(SDK::ConnectionError) { @client.transport.request(:post, '/x', idempotency_key: false) }
    assert_requested stub, times: 1
  end
end
