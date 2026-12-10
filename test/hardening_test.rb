# frozen_string_literal: true

require 'test_helper'
require 'digest'
require 'time'

class HardeningTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK

  def md5(text) = Digest::MD5.hexdigest(text)

  def content_url(file_id = 1) = "#{BASE}/projects/1/files/#{file_id}/locales/fr/content"

  def in_tmp(&)
    Dir.mktmpdir('wti-hard', &)
  end

  # --- sync -------------------------------------------------------------------------------

  def test_null_checksum_without_a_local_copy_is_downloaded
    in_tmp do |dir|
      stub_manifest(manifest_item('doc.docx', nil))
      stub_request(:get, content_url).to_return(status: 200, body: 'bytes')

      summary = @client.sync(1, dir)

      assert_equal %i[downloaded], summary.entries.map(&:status)
      assert_equal 'bytes', File.read(File.join(dir, 'doc.docx'))
    end
  end

  def test_null_checksum_with_a_local_copy_is_still_fetched
    in_tmp do |dir|
      File.write(File.join(dir, 'doc.docx'), 'old')
      stub_manifest(manifest_item('doc.docx', nil))
      stub_request(:get, content_url).to_return(status: 200, body: 'new')

      assert_equal %i[downloaded], @client.sync(1, dir).entries.map(&:status)
    end
  end

  def test_checksum_compares_case_insensitively
    in_tmp do |dir|
      File.write(File.join(dir, 'fr.yml'), 'same')
      stub_manifest(manifest_item('fr.yml', md5('same').upcase))

      assert_equal %i[unchanged], @client.sync(1, dir).entries.map(&:status)
    end
  end

  def test_a_tilde_path_is_a_plain_file_name
    in_tmp do |dir|
      stub_manifest(manifest_item('~backup/fr.yml', md5('x')))
      stub_request(:get, content_url).to_return(status: 200, body: 'x')

      summary = @client.sync(1, dir)

      assert_equal %i[downloaded], summary.entries.map(&:status)
      assert_equal 'x', File.read(File.join(dir, '~backup/fr.yml'))
    end
  end

  def test_duplicate_paths_are_skipped
    in_tmp do |dir|
      stub_manifest(manifest_item('fr.yml', md5('a'), file_id: 1), manifest_item('fr.yml', md5('b'), file_id: 2),
                    manifest_item('./x', md5('c'), file_id: 3))
      stub_request(:get, content_url(1)).to_return(status: 200, body: 'a')
      stub_request(:get, content_url(3)).to_return(status: 200, body: 'c')

      summary = @client.sync(1, dir)

      assert_equal %i[downloaded skipped downloaded], summary.entries.map(&:status)
      assert_equal 'duplicate path', summary.skipped.first.reason
      assert_not_requested :get, content_url(2)
    end
  end

  def test_an_authentication_error_stops_the_other_downloads_and_raises
    in_tmp do |dir|
      stub_manifest(*(1..6).map { |i| manifest_item("f#{i}.yml", md5('x'), file_id: i) })
      stub_request(:get, content_url(1)).to_return(json(401, error_body('invalid_token')))
      stub_request(:get, %r{/files/[2-6]/}).to_return(status: 200, body: 'x')

      assert_raises(SDK::AuthenticationError) { @client.sync(1, dir, concurrency: 1) }
      assert_not_requested :get, %r{/files/[2-6]/}
    end
  end

  def test_a_raising_callback_stops_the_sync_after_every_worker_joined
    in_tmp do |dir|
      stub_manifest(*(1..5).map { |i| manifest_item("f#{i}.yml", md5('x'), file_id: i) })
      stub_request(:get, %r{/content\z}).to_return(status: 200, body: 'x')
      calls = 0

      error = assert_raises(RuntimeError) { @client.sync(1, dir, concurrency: 1) { (calls += 1) && raise('boom') } }

      assert_equal 'boom', error.message
      assert_equal 1, calls
      assert_requested :get, %r{/content\z}, times: 1
    end
  end

  def test_a_long_file_not_ready_wait_fails_that_file_without_sleeping
    in_tmp do |dir|
      stub_manifest(manifest_item('fr.yml', md5('x')))
      stub_request(:get, content_url).to_return(json(409, error_body('file_not_ready'), 'Retry-After' => '600'))

      summary = @client.sync(1, dir)

      assert_equal %i[failed], summary.entries.map(&:status)
      assert_empty @sleeps
    end
  end

  def test_replacing_a_file_keeps_its_mode_and_new_files_follow_the_umask
    in_tmp do |dir|
      old = File.join(dir, 'fr.yml')
      File.write(old, 'old')
      File.chmod(0o600, old)
      stub_manifest(manifest_item('fr.yml', md5('new')), manifest_item('de.yml', md5('n'), file_id: 2))
      stub_request(:get, content_url(1)).to_return(status: 200, body: 'new')
      stub_request(:get, content_url(2)).to_return(status: 200, body: 'n')

      @client.sync(1, dir)

      assert_equal 0o600, File.stat(old).mode & 0o777
      assert_equal 0o666 & ~File.umask, File.stat(File.join(dir, 'de.yml')).mode & 0o777
    end
  end

  def test_concurrency_must_be_positive
    [0, -1, 'x'].each { |bad| assert_raises(ArgumentError) { @client.sync(1, Dir.tmpdir, concurrency: bad) } }
  end

  # --- secrets ----------------------------------------------------------------------------

  def test_inspect_and_to_s_never_show_the_token
    api = @client.segments
    [@client, @client.transport, api, @client.transport.config].each do |object|
      refute_includes object.inspect, 'wti_secret'
      refute_includes object.to_s, 'wti_secret'
    end
    assert_includes @client.inspect, 'webtranslateit.com/api/v2'
  end

  # --- Retry-After ------------------------------------------------------------------------

  def test_retry_after_accepts_an_http_date
    date = (Time.now + 10).httpdate
    stub_request(:get, "#{BASE}/projects").to_return(json(429, error_body('rate_limited'), 'Retry-After' => date),
                                                     json(200, { data: [], has_more: false }))

    @client.projects.list_projects

    assert_operator @sleeps.first, :>=, 8
    assert_operator @sleeps.first, :<=, 11
  end

  def test_a_429_asking_for_more_than_the_cap_raises_without_sleeping
    stub = stub_request(:get, "#{BASE}/projects").to_return(json(429, error_body('rate_limited'), 'Retry-After' => '120'))

    error = assert_raises(SDK::RateLimitError) { @client.projects.list_projects }

    assert_equal 120.0, error.retry_after
    assert_empty @sleeps
    assert_requested stub, times: 1
  end

  def test_a_503_asking_for_more_than_the_cap_raises_without_sleeping
    stub_request(:get, "#{BASE}/projects").to_return(json(503, error_body('service_unavailable'), 'Retry-After' => '3600'))

    assert_raises(SDK::ServerError) { @client.projects.list_projects }
    assert_empty @sleeps
  end

  def test_the_cap_is_configurable
    client = SDK::Client.new(token: 't', max_retry_wait: 300, sleeper: ->(s) { @sleeps << s })
    stub_request(:get, "#{BASE}/projects").to_return(json(429, error_body('rate_limited'), 'Retry-After' => '120'),
                                                     json(200, { data: [], has_more: false }))

    client.projects.list_projects

    assert_operator @sleeps.first, :>=, 120
  end

  # --- unreadable answers -----------------------------------------------------------------

  def test_wrong_content_type_is_a_response_parse_error
    stub_request(:get, "#{BASE}/projects").to_return(status: 200, body: '<html>', headers: { 'Content-Type' => 'text/html' })

    error = assert_raises(SDK::ResponseParseError) { @client.projects.list_projects }

    assert_equal 200, error.status
  end

  def test_invalid_json_is_a_response_parse_error
    stub_request(:get, "#{BASE}/projects").to_return(status: 200, body: '{nope', headers: JSON_HEADERS)

    assert_raises(SDK::ResponseParseError) { @client.projects.list_projects }
  end

  def test_a_model_the_generator_rejects_is_a_response_parse_error
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(json(200, { id: 7 }))

    error = assert_raises(SDK::ResponseParseError) { @client.imports.get_import(1, 7) }

    assert_equal 200, error.status
    refute_kind_of ArgumentError, error
  end

  def test_an_unreadable_manifest_raises
    stub_request(:get, "#{BASE}/projects/1/file_manifest").to_return(json(200, { data: [] }))

    assert_raises(SDK::ResponseParseError) { @client.sync(1, Dir.tmpdir) }
  end

  def test_a_409_detail_without_a_message_still_drives_push
    busy = { error: { type: 'conflict_error', code: 'import_in_progress', message: 'busy', request_id: 'r',
                      details: [{ import_id: 99 }] } }
    stub_request(:put, content_url).to_return(json(409, busy), json(200, import_body(unchanged: true)))
    stub_request(:get, "#{BASE}/projects/1/imports/99").to_return(json(200, import_body(id: 99)))

    assert_equal :unchanged, @client.push(1, 1, 'fr', 'x').status
  end

  # --- pagination -------------------------------------------------------------------------

  def test_has_more_without_a_cursor_raises
    stub_request(:get, "#{BASE}/projects/1/segments").to_return(
      json(200, { data: [segment_body(1)], has_more: true, next_cursor: nil })
    )

    assert_raises(SDK::PaginationError) { @client.paginate(:segments, :list_segments, project_id: 1).to_a }
  end

  def test_a_repeated_cursor_raises_instead_of_looping
    stub_request(:get, %r{/projects/1/segments}).to_return(
      json(200, { data: [segment_body(1)], has_more: true, next_cursor: 'same' })
    )

    assert_raises(SDK::PaginationError) { @client.paginate(:segments, :list_segments, project_id: 1).to_a }
    assert_requested :get, %r{/segments}, times: 2
  end

  # --- smaller things ---------------------------------------------------------------------

  def test_if_match_quotes_a_bare_md5_and_leaves_etags_alone
    bare = stub_request(:put, content_url).with(headers: { 'If-Match' => %("#{md5('x')}") })
                                          .to_return(json(200, import_body))
    quoted = stub_request(:put, content_url(2)).with(headers: { 'If-Match' => 'W/"abc"' })
                                               .to_return(json(200, import_body))

    @client.push(1, 1, 'fr', 'x', if_match: md5('x'))
    @client.push(1, 2, 'fr', 'x', if_match: 'W/"abc"')

    assert_requested bare
    assert_requested quoted
  end

  def test_max_retries_is_validated
    [-1, 1.5, '3', nil].each { |bad| assert_raises(ArgumentError) { SDK::Client.new(token: 't', max_retries: bad) } }
    SDK::Client.new(token: 't', max_retries: 0)
  end

  def test_base_url_is_validated
    ['webtranslateit.com/api/v2', 'http://example.com/api', 'ftp://example.com', 'https://user:pw@example.com',
     'https://example.com/api?x=1', 'not a url'].each do |bad|
      assert_raises(ArgumentError, bad) { SDK::Client.new(token: 't', base_url: bad) }
    end
    ['http://localhost:3000/api/v2', 'http://127.0.0.1/api', 'http://[::1]:3000/api',
     'https://example.com/api/v2'].each do |ok|
      SDK::Client.new(token: 't', base_url: ok)
    end
  end

  def test_raw_idempotency_key_check_is_case_insensitive
    stub = stub_request(:post, "#{BASE}/x").with(headers: { 'Idempotency-Key' => 'mine' }).to_return(json(200, {}))

    @client.transport.request(:post, '/x', headers: { 'idempotency-key' => 'mine' })

    assert_requested stub
  end
end
