# Changelog

## 0.1.0.alpha.0

First alpha, built from the API v2 contract `2.0.0-beta.1`.

- Generated client (OpenAPI Generator 7.28.0, Faraday) under `WebTranslateIt::SDK::Generated`.
- `WebTranslateIt::SDK::Client`: bearer token, base URL, timeout, retries, `User-Agent`.
- Typed errors (`ApiError` and one subclass per status family).
- Retries: 429 after `Retry-After`; 502/503/504 and connection errors on safe requests, with
  backoff and jitter. Automatic `Idempotency-Key` on every POST.
- `paginate`, `wait_for_import`, `push`, `push_many` and `sync`.

Note for maintainers: the generated code embeds the gem version, so after bumping
`lib/webtranslateit/sdk/version.rb` run `scripts/generate` and commit the result (CI checks it).
