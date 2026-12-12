# frozen_string_literal: true

require 'uri'

module WebTranslateIt
  module SDK
    # Outcome of one push. `status` is :unchanged (HTTP 200), :imported (202, import succeeded),
    # :queued (202 with wait: false) or :failed (only from #push_many, with `error`).
    PushResult = Struct.new(:file_id, :locale_code, :status, :import, :error, keyword_init: true) do
      def unchanged? = status == :unchanged
      def failed? = status == :failed
    end

    # The entry point. Every generated tag class is a method (client.segments, client.files...)
    # already configured with the token, retries and typed errors; on top of that sit
    # #paginate, #wait_for_import, #push and #sync.
    class Client
      include ImportWaits
      include Operations

      DEFAULT_BASE_URL = 'https://webtranslateit.com/api/v2'
      PUSH_OPTIONS = %i[merge keep_missing minor_changes if_match].freeze

      LOCAL_HOSTS = %w[localhost 127.0.0.1 [::1]].freeze

      attr_reader :transport, :sleeper, :max_retry_wait

      # token:       API token ("wti_..."), sent as a Bearer token.
      # max_retries: retries after the first attempt (default 4, so 5 attempts at most).
      # max_retry_wait: longest wait the server may ask for (Retry-After); asking more raises instead.
      # sleeper:     anything with #call(seconds); clock: anything with #call returning seconds
      #              (monotonic). Replace both to make tests instant.
      # logger:      a Logger. With debug: true every request (line, headers, status, timing) is
      #              logged at debug level, Authorization redacted; without a logger, to $stderr.
      # on_retry:    ->(attempt:, wait:, error:) {}, called before each retry sleep.
      # user_agent:  suffix appended to the SDK's User-Agent, for example "wti/4.0.0".
      # proxy:       proxy URL (or Faraday proxy hash). Without it, http_proxy/https_proxy/no_proxy
      #              of the environment apply.
      def initialize(token:, base_url: DEFAULT_BASE_URL, timeout: 60, max_retries: 4, max_retry_wait: 60,
                     sleeper: Kernel.method(:sleep), clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     logger: nil, debug: false, on_retry: nil, user_agent: nil, proxy: nil)
        raise ArgumentError, 'token is required' if token.to_s.empty?
        raise ArgumentError, 'max_retries must be an integer >= 0' unless max_retries.is_a?(Integer) && max_retries >= 0

        @sleeper = sleeper
        @clock = clock
        @max_retry_wait = max_retry_wait
        @on_retry = on_retry
        @base_url = base_url
        @config = build_config(token, base_url, timeout, proxy)
        @transport = Transport.new(@config, max_retries: max_retries, sleeper: sleeper, max_retry_wait: max_retry_wait,
                                            on_retry: on_retry, logger: (logger || Logger.new($stderr) if debug))
        @transport.user_agent = ["webtranslateit-ruby/#{VERSION}", user_agent].compact.join(' ')
      end

      # Never shows the token.
      def inspect = "#<#{self.class} base_url=#{@base_url}>"
      alias to_s inspect

      # One reader per generated tag class: FilesApi -> client.files.
      Generated.constants.grep(/\A(.+)Api\z/) { Regexp.last_match(1) }.each do |name|
        method_name = name.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
        api_class = Generated.const_get("#{name}Api")
        define_method(method_name) { (@apis ||= {})[method_name] ||= api_class.new(@transport) }
      end

      # Yields every item of every page of a list operation (an Enumerator without a block).
      #   client.paginate(:segments, :list_segments, project_id: 1, limit: 100).each { |s| ... }
      # Path parameters and filters are all keywords; the operation is a generated method name.
      def paginate(api, operation, **params, &block)
        return enum_for(:paginate, api, operation, **params) unless block

        api = public_send(api) if api.is_a?(Symbol)
        operation = api.method(operation)
        names = operation.parameters.filter_map { |kind, name| name if kind == :req }
        args = names.map { |name| params.fetch(name) { raise ArgumentError, "missing keyword: #{name}" } }
        query = params.except(*names)
        seen = Set[query[:cursor]]
        loop do
          page = operation.call(*args, query)
          page.data.each(&block)
          break unless page.has_more

          cursor = next_cursor(page, seen)
          query = query.merge(cursor: cursor)
        end
      end

      # Polls until the import succeeded (returns it) or failed (raises ImportFailedError). Raises
      # WaitTimeoutError after `timeout` seconds. A block receives the import after each poll.
      def wait_for_import(project_id, import_id, timeout: 300, interval: 1.0)
        deadline = @clock.call + timeout
        loop do
          import = imports.get_import(project_id, import_id)
          yield import if block_given?
          return import if import.status == Generated::ImportStatus::SUCCEEDED
          raise ImportFailedError, import if import.status == Generated::ImportStatus::FAILED

          if @clock.call + interval > deadline
            raise WaitTimeoutError.new("import #{import_id} not finished after #{timeout}s", import: import)
          end

          @sleeper.call(interval)
        end
      end

      # Uploads one file in one language. `source` is a Pathname (read from disk), an IO, or a
      # String of raw bytes (a String is never taken for a path). Options: merge, keep_missing,
      # minor_changes, if_match. Returns a PushResult; with wait: true (default) a 202 waits for
      # the import and raises ImportFailedError if it fails. A block receives each import poll.
      def push(project_id, file_id, locale_code, source, wait: true, timeout: 300, interval: 1.0, **options, &progress)
        unknown = options.keys - PUSH_OPTIONS
        raise ArgumentError, "unknown option(s): #{unknown.join(', ')}" unless unknown.empty?

        options = options.merge(if_match: quote_etag(options[:if_match])) if options[:if_match]

        import, status = upload(project_id, file_id, locale_code, read_source(source), options, timeout, interval)
        result = PushResult.new(file_id: file_id, locale_code: locale_code, import: import)
        if status == 200
          result.status = :unchanged
        elsif wait
          result.import = wait_for_import(project_id, import.id, timeout: timeout, interval: interval, &progress)
          result.status = :imported
        else
          result.status = :queued
        end
        result
      end

      # Pushes several files in order (a source file before its translations). `uploads` are hashes
      # with :file_id, :locale_code, :source. Yields each PushResult as soon as it is known and
      # returns them all; a failing file becomes a :failed result, except authentication errors,
      # which are raised. Options are those of #push.
      def push_many(project_id, uploads, **options)
        uploads.map do |upload|
          result = begin
            push(project_id, upload[:file_id], upload[:locale_code], upload[:source], **options)
          rescue AuthenticationError
            raise
          rescue Error => e
            PushResult.new(file_id: upload[:file_id], locale_code: upload[:locale_code], status: :failed, error: e)
          end
          yield result if block_given?
          result
        end
      end

      # Downloads what changed into `directory` (see Syncer). Yields a SyncEntry per file as it
      # finishes (calls are serialized) and returns a SyncSummary.
      def sync(project_id, directory, locales: nil, concurrency: 4, &on_event)
        Syncer.new(self, project_id, directory, locales: locales, concurrency: concurrency, &on_event).run
      end

      private

      def next_cursor(page, seen)
        cursor = page.next_cursor
        raise PaginationError, 'has_more is true but next_cursor is empty' if cursor.to_s.empty?
        raise PaginationError, "next_cursor #{cursor.inspect} repeats" unless seen.add?(cursor)

        cursor
      end

      # A bare 32-character hex value (an MD5) is quoted as an ETag; anything else goes as given.
      def quote_etag(value)
        value.to_s.match?(/\A\h{32}\z/) ? %("#{value}") : value
      end

      def parse_base_url(base_url)
        uri = URI(base_url.to_s)
        raise ArgumentError, "base_url needs a scheme: #{base_url.inspect}" unless uri.scheme && uri.host
        raise ArgumentError, 'base_url must not carry credentials or a query' if uri.userinfo || uri.query || uri.fragment
        raise ArgumentError, 'base_url must be http or https' unless %w[http https].include?(uri.scheme)
        if uri.scheme == 'http' && !LOCAL_HOSTS.include?(uri.host)
          raise ArgumentError, 'base_url must use https (http is only allowed for localhost)'
        end

        uri
      rescue URI::InvalidURIError
        raise ArgumentError, "invalid base_url: #{base_url.inspect}"
      end

      def build_config(token, base_url, timeout, proxy)
        uri = parse_base_url(base_url)
        Generated::Configuration.new.tap do |config|
          config.access_token = token
          config.proxy = proxy
          config.scheme = uri.scheme
          config.host = uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"
          config.base_path = uri.path
          config.timeout = timeout
          config.logger = Logger.new(File::NULL)
          config.define_singleton_method(:inspect) { "#<#{self.class} base_url=#{base_url}>" }
        end
      end

      def upload(project_id, file_id, locale_code, bytes, options, timeout, interval)
        retried = false
        begin
          data, status, = files.upload_file_content_with_http_info(project_id, file_id, locale_code, bytes, options)
          [data, status]
        rescue ConflictError => e
          running = e.code == 'import_in_progress' && e.details.first&.import_id
          raise if retried || !running

          retried = true
          wait_out(project_id, running, timeout, interval)
          retry
        end
      end

      # Waits for someone else's import; whether it succeeds is not our concern.
      def wait_out(project_id, import_id, timeout, interval)
        wait_for_import(project_id, import_id, timeout: timeout, interval: interval)
      rescue ImportFailedError
        nil
      end

      def read_source(source)
        return File.binread(source) if source.is_a?(Pathname)
        return source.read.b if source.respond_to?(:read)

        source.to_s.b
      end
    end
  end
end
