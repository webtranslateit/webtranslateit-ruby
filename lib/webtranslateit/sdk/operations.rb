# frozen_string_literal: true

require 'uri'

module WebTranslateIt
  module SDK
    # Result of Client#download. `status` is :downloaded or :not_modified (then `body` is nil);
    # `etag` is the quoted ETag as the server sent it and `checksum` the same without quotes.
    DownloadResult = Struct.new(:status, :body, :etag, :checksum, keyword_init: true) do
      def not_modified? = status == :not_modified
    end

    # Result of Client#create_file: the generated SourceFile and its FileImport.
    CreateFileResult = Struct.new(:file, :import, keyword_init: true)

    # Client operations that wrap several requests: single-file download, create-and-wait, and
    # polling many imports at once. Included by Client.
    module Operations
      MAX_NOT_READY_RETRIES = 5
      MIN_POLL_GAP = 0.5 # seconds between two import polls: 2 requests per second at most
      FINAL_IMPORT_STATUSES = [Generated::ImportStatus::SUCCEEDED, Generated::ImportStatus::FAILED].freeze

      # Downloads one file in one language. With `etag:` (as the API returned it, or a bare MD5)
      # the server answers 304 when nothing changed. A 409 file_not_ready is retried after its
      # Retry-After (at most 5 times, never above max_retry_wait); after that the ConflictError
      # is raised. Other errors are the typed ones.
      def download(project_id, file_id, locale_code, etag: nil)
        headers = { 'Accept' => 'application/octet-stream' }
        headers['If-None-Match'] = quote_etag(etag) if etag
        locale = URI.encode_www_form_component(locale_code)
        response = fetch_content("/projects/#{project_id}/files/#{file_id}/locales/#{locale}/content", headers)
        not_modified = response.status == 304
        new_etag = response.headers['ETag'] || headers['If-None-Match']
        DownloadResult.new(status: not_modified ? :not_modified : :downloaded, body: (response.body unless not_modified),
                           etag: new_etag, checksum: new_etag&.delete_prefix('W/')&.delete('"'))
      end

      # Creates a source file from raw bytes (`body`: Pathname, IO or String of bytes, as in #push)
      # at `path`, then, with wait: true (default), waits for its import and raises
      # ImportFailedError if it fails. Returns a CreateFileResult.
      def create_file(project_id, path, body, wait: true, timeout: 300, interval: 1.0, &progress)
        created = files.create_file(path, project_id, read_source(body))
        import = created.file_import
        import = wait_for_import(project_id, import.id, timeout: timeout, interval: interval, &progress) if wait && import
        CreateFileResult.new(file: created.file, import: import)
      end

      # One import, as getImport answers it.
      def import_status(project_id, import_id) = imports.get_import(project_id, import_id)

      # Polls several imports round-robin, at most 2 requests per second, and yields each one as
      # soon as it is final (succeeded or failed; a failure is not raised). Each import is polled
      # about every `interval` seconds when there are few of them. Returns the final imports in the
      # order they finished. Raises WaitTimeoutError after `timeout` seconds, naming the pending ones.
      def wait_for_imports(project_id, import_ids, interval: 1.0, timeout: 300)
        pending = import_ids.to_a.uniq
        deadline = @clock.call + timeout
        finished = []
        last_poll = nil
        until pending.empty?
          pending.dup.each do |id|
            last_poll = pace(last_poll, [MIN_POLL_GAP, interval.to_f / pending.size].max, deadline, pending)
            import = import_status(project_id, id)
            next unless FINAL_IMPORT_STATUSES.include?(import.status)

            pending.delete(id)
            finished << import
            yield import if block_given?
          end
        end
        finished
      end

      private

      # Sleeps until `gap` seconds passed since `last_poll`; returns the time of the next poll.
      def pace(last_poll, gap, deadline, pending)
        wait = last_poll ? [(last_poll + gap) - @clock.call, 0].max : 0
        raise WaitTimeoutError, "imports #{pending.join(', ')} not finished in time" if @clock.call + wait > deadline

        @sleeper.call(wait) if wait.positive?
        @clock.call
      end

      def fetch_content(url, headers)
        tries = 0
        begin
          @transport.request(:get, url, headers: headers, accept: [304])
        rescue ConflictError => e
          raise unless e.code == 'file_not_ready' && (e.retry_after || 0) <= @max_retry_wait
          raise if (tries += 1) > MAX_NOT_READY_RETRIES

          wait = e.retry_after || 1
          @on_retry&.call(attempt: tries, wait: wait, error: e)
          @sleeper.call(wait)
          retry
        end
      end
    end
  end
end
