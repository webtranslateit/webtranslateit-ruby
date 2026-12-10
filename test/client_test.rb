# frozen_string_literal: true

require 'test_helper'

class ClientTest < Minitest::Test
  include TestHelper

  def test_versions_are_recorded
    assert_equal '0.1.0.alpha.0', WebTranslateIt::SDK::VERSION
    assert_equal '2.0.0-beta.1', WebTranslateIt::SDK::CONTRACT_VERSION
  end

  def test_every_generated_tag_class_is_exposed
    tags = WebTranslateIt::SDK::Generated.constants.grep(/Api\z/)
    refute_empty tags
    tags.each do |tag|
      reader = tag.to_s.delete_suffix('Api').gsub(/([a-z])([A-Z])/, '\1_\2').downcase
      assert_instance_of WebTranslateIt::SDK::Generated.const_get(tag), @client.public_send(reader)
    end
    %i[tokens projects locales files imports segments translations glossary members teams invitations discussions
       webhooks attachments meta].each { |reader| assert_respond_to @client, reader }
  end

  def test_sends_bearer_token_user_agent_and_uses_base_url
    stub = stub_request(:get, 'http://localhost:3000/api/v2/projects')
           .with(headers: { 'Authorization' => 'Bearer wti_secret',
                            'User-Agent' => "webtranslateit-ruby/#{WebTranslateIt::SDK::VERSION}" })
           .to_return(json(200, { data: [], has_more: false, next_cursor: nil }))
    client = WebTranslateIt::SDK::Client.new(token: 'wti_secret', base_url: 'http://localhost:3000/api/v2')

    assert_empty client.projects.list_projects.data
    assert_requested stub
  end

  def test_token_is_required
    assert_raises(ArgumentError) { WebTranslateIt::SDK::Client.new(token: '') }
  end

  def test_pagination_walks_three_pages
    cursors = [nil, 'c2', 'c3']
    cursors.each_with_index do |cursor, i|
      query = cursor ? { 'limit' => '2', 'cursor' => cursor } : { 'limit' => '2' }
      last = i == 2
      stub_request(:get, "#{BASE}/projects/1/segments").with(query: query).to_return(
        json(200,
             { data: [segment_body((i * 2) + 1), segment_body((i * 2) + 2)], has_more: !last,
               next_cursor: last ? nil : cursors[i + 1] })
      )
    end

    ids = @client.paginate(:segments, :list_segments, project_id: 1, limit: 2).map(&:id)

    assert_equal [1, 2, 3, 4, 5, 6], ids
  end

  def test_pagination_requires_path_parameters
    assert_raises(ArgumentError) { @client.paginate(:segments, :list_segments).to_a }
  end

  def test_wait_for_import_returns_the_succeeded_import
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(
      json(200, import_body(status: 'processing')), json(200, import_body(status: 'succeeded'))
    )
    seen = []

    import = @client.wait_for_import(1, 7, interval: 2) { |i| seen << i.status }

    assert_equal 'succeeded', import.status
    assert_equal %w[processing succeeded], seen
    assert_equal [2], @sleeps
  end

  def test_wait_for_import_raises_with_the_import_when_it_failed
    issue = { code: 'validation_failed', message: 'bad file' }
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(json(200, import_body(status: 'failed', errors: [issue])))

    error = assert_raises(WebTranslateIt::SDK::ImportFailedError) { @client.wait_for_import(1, 7) }

    assert_equal 7, error.import.id
    assert_equal 1, error.errors.size
  end

  def test_wait_for_import_times_out
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(json(200, import_body(status: 'queued')))

    error = assert_raises(WebTranslateIt::SDK::WaitTimeoutError) { @client.wait_for_import(1, 7, timeout: 3, interval: 1) }

    assert_equal 'queued', error.import.status
    assert_equal [1, 1, 1], @sleeps # fake clock: polls at t=0,1,2,3, then gives up
  end
end
