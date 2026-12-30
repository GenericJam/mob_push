# Changelog

All notable changes to **mob_push** are documented here.

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versioning: [SemVer](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

## [0.2.5] - 2026-12-30

### Fixed

- **No more Req deprecation warning on every push** (MOB-614). On Req
  0.7, each `MobPush.send/3` printed "setting `:finch` to a Finch pool name
  is deprecated", because mob_push named its Finch pools with a bare
  `finch: pool`. It now uses `finch: [name: pool]`, the form Req 0.7
  introduced.

### Changed

- **Requires Req 0.7 or later** (was `~> 0.5`). Req 0.5 and 0.6 don't
  accept `finch: [name: pool]`. An app held to an older Req by another
  dependency can stay on mob_push 0.2.4.

## [0.2.4] - 2026-10-15

### Security

- **`mix mob_push.setup.fcm` sign-in now uses `state` and PKCE** (MOB-213).
  The Google OAuth loopback flow sent no `state` and no PKCE challenge, and
  its callback listener took the first authorization code that reached it.
  Another local process or a web page that found the port could deliver a
  code from a different Google account (the wizard would then set up FCM in
  that account's Firebase project), and a code intercepted on its way to the
  listener could be redeemed without proof that it came from this sign-in.
  Each sign-in now generates a random `state` and an S256 PKCE
  verifier, sends `state`, `code_challenge` and `code_challenge_method=S256`
  to Google, refuses a callback whose `state` is missing or different
  (compared in constant time) without exchanging its code, and sends the
  `code_verifier` in the token exchange. The listener accepts one callback
  and closes before the exchange, so a second callback is refused, and it
  now listens on `127.0.0.1` only (it was bound to every interface), with
  `http://127.0.0.1:<port>/callback` as the redirect URI. Google Desktop-app
  OAuth clients accept any loopback port, so existing
  `GOOGLE_OAUTH_CLIENT_ID` / `GOOGLE_OAUTH_CLIENT_SECRET` setups need no
  change.

## [0.2.3] - 2026-10-15

### Fixed

- **Booting no longer connects to Apple when APNs isn't configured**
  (MOB-317). `MobPush.Application` opened HTTP/2 pools to both
  `api.push.apple.com` and `api.sandbox.push.apple.com` at every boot, so
  every `mix test` and dev boot of a host app made four TLS connections to
  Apple, and offline logged `Failed to connect to https://api.push.apple.com:443`
  and retried for the life of the VM. Now APNs has its own Finch
  (`MobPush.APNSFinch`) that connects at boot only to the host of the
  `:apns` `env` configured then, and to none without `:apns` config. Its
  other pools start on the first send to a host and are HTTP/2 too, so
  `:apns` config set or changed after boot still works. FCM keeps
  `MobPush.Finch`.

  **Upgrading:** any `:apns` config counts, placeholders included, so a
  `config/runtime.exs` that sets `:apns` in every env still connects to
  that env's host on dev and test boots. That's what the README, `mix
  mob_push.install` and `mix mob_push.setup.apns` wrote. The README and
  the install task's skip option now set it only when `APNS_KEY_FILE` is
  set; to stop the connections, wrap an existing `config :mob_push, :apns`
  the same way (`if System.get_env("APNS_KEY_FILE") do … end`) or skip it
  in test (`if config_env() != :test do … end`).

## [0.2.2] - 2026-10-02

### Fixed

- **The first push after boot no longer fails with `pool_not_available`**
  (MOB-318). Until its HTTP/2 connection to Apple is up, Finch 0.22/0.23
  reject requests without sending them (`%Req.HTTPError{reason:
  :pool_not_available}`; older Finch says `:disconnected`), and the POST
  was not retried, so a wake sent right after boot was lost. APNs and FCM
  requests now retry errors that guarantee the server did not process the
  request: Finch never sent it (`pool_not_available`, `disconnected`), the
  connection stopped taking writes before the request was fully written
  (`read_only`), or the server's GOAWAY or REFUSED_STREAM rejected it
  unprocessed (`unprocessed`, `{:server_closed_request, :refused_stream}`).
  Backoff is short, and no retry starts later than 1.5 s after the first
  attempt, so a caller waits at most that plus one attempt. Timeouts,
  connections closed mid-request and every HTTP response are still
  returned at once, since the push may already have been delivered.

- **APNs `apns-push-type` header now branches on payload shape** (MOB-84).
  The header was hardcoded to `"alert"`, so a truly silent push
  (`content_available: true` with no user-visible fields) was rejected
  by Apple with HTTP 400 `BadPushType`. The new
  `MobPush.APNS.push_type_for/1` returns `"background"` for a pure
  silent push and `"alert"` otherwise (including hybrid
  alert+content_available payloads, which Apple treats as alert-type
  per docs).

- **FCM silent pushes are now data-only, so they wake a backgrounded
  Android app.** A payload with `content_available: true` and no
  user-visible fields (title/body/subtitle/sound/badge) used to carry a
  `notification` block; Android then handled it in the system tray and
  never called `FirebaseMessagingService.onMessageReceived`, so mob_wake
  handlers didn't fire. The silent message now has no `notification`
  block and no `mob_notification_json`, and defaults
  `android.priority` to `"high"` so Doze doesn't hold it (a caller's
  `:android` options still win). Pushes with a title and
  `content_available: true` are unchanged.

### Changed

- **`MobPush.APNS.build_aps/1` no longer requires `:title` and `:body`.**
  A payload with just `content_available: true` (or with `:data` alone)
  now produces a valid `aps` map without the `"alert"` key — matching
  Apple's requirement that `background` push type carries no alert.
  Existing alert payloads are unchanged (title/body still populate
  `aps.alert` when present).

- **An FCM payload that is neither silent nor has a string `:title` and
  `:body` raises `ArgumentError`** naming both ways to fix it (add title
  and body, or set `content_available: true` for a silent push), instead
  of a `KeyError`.

- **`mix mob_push.setup.fcm` requires your own Google OAuth client**
  (MOB-85). mob_push no longer ships a placeholder client. Create a
  "Desktop app" OAuth 2.0 client in Google Cloud Credentials and export
  `GOOGLE_OAUTH_CLIENT_ID` and `GOOGLE_OAUTH_CLIENT_SECRET` before running
  the wizard; without them it stops with instructions. Alternatively, set
  up FCM manually with an existing Firebase service-account key.
