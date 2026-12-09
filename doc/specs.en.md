# offline_web_proxy Specification

A local proxy server with offline support that runs within a Flutter app.
The purpose is to enable existing web systems to work as apps without being aware of online/offline status.

This proxy server relays HTTP requests sent from WebView, forwarding them to the upstream server when online, and returning responses from cache when offline. Additionally, it provides seamless offline support by storing update requests (POST/PUT/DELETE) in a queue when offline and automatically sending them when connectivity is restored.

---

## [1] Basic Configuration

### Architecture Overview

- **Base Technology**: shelf (Dart's lightweight HTTP server framework), shelf_router (routing), shelf_proxy (proxy functionality)
- **Communication Path**: WebView → http://127.0.0.1:<port> → (proxy) → Upstream Server
- **Data Persistence**: Local storage using Hive. Cookies, the queue, the quarantine store and the dropped history are encrypted with AES-256 (sections [4] and [5])
- **Cache-Control Support**: Use response headers for storage eligibility and fallback eligibility

### Data Processing Strategy

- **Cache**: Store successful GET responses in file-based storage. Do not use proxy cache to suppress online requests, and limit its use to offline or upstream-unreachable fallback
- **Queue**: Manage POST/PUT/DELETE requests in FIFO (First In First Out). Send sequentially when network recovers
- **Offline Response**: Return cache when cache hit, display fallback page when uncached (the page reloads itself once the upstream is reachable again)
- **Static Resources**: Index files under `assets/static/` that are declared in `pubspec.yaml` and listed in `AssetManifest.json`, and serve them as bundled assets

### Data Stored on the Device

The proxy stores data in Hive boxes and in secure storage. In an encrypted box only the values are encrypted, and the box keys stay in the clear (IDs derived from the stored time for the queue, the quarantine store and the dropped history; the domain, path, name and so on for cookies). Hive writes the key length in a single byte, so a key over 255 bytes in UTF-8 (such as a cookie with a long path or name) is stored as `sha256:` followed by its SHA-256 in hex. From 0.26.0 idempotency keys are replaced by an HMAC whatever their length (see "Retention Period" in [6]). A key that starts with `sha256:` is replaced the same way whatever its length, so that a short `sha256:<64 hex digits>` key never points at the record of another, longer key. **The queue and the quarantine store keep the request headers and body as they were sent.** The content, encryption and retention of each location are as follows.

| Location | Content | Encryption | Retention |
| --- | --- | --- | --- |
| `proxy_cookies_secure` | Cookies (name, value, domain, path, expiry, attributes). Keys consist of the domain, path, name and so on (the SHA-256 when over 255 bytes in UTF-8) | Values only (AES-256) | An expired cookie is removed when the cookies to send are looked up. `clearCookies()` removes them |
| `proxy_queue_secure` | Unsent update requests (URL with query, method, headers, body, acceptance time, idempotency key and so on; the HMAC of the owner when `queueOwnerResolver` is set). Keys are IDs derived from the time the request was stored | Values only (AES-256) | Until the request is sent, or moved to the quarantine store or the dropped history. By default up to 1000 requests and 50 MiB; requests beyond that are not stored ("Retention Limits" in [5]) |
| `proxy_quarantined_requests_secure` | Requests the upstream rejected with 4xx: the queued content (headers and body included) plus the quarantine time, status code and reason. With `quarantineResponseBodyMaxBytes` set, also the start of the refusing response body (see "Response Body Kept with a Quarantined Request" in [5]) | Values only (AES-256) | Until resent or discarded. Limited to 30 days, 1000 entries and 20 MB by default (see "Retention Limits" in [5]) |
| `proxy_dropped_requests_secure` | History of requests removed from the queue or the quarantine store (URL with query, method, time, reason, status code, error message, whether acknowledged, idempotency key, time first accepted). No headers or body | Values only (AES-256) | 30 days by default. The count limit (1000 by default) applies to acknowledged entries only |
| `proxy_cache_index_secure`, `proxy_cache_body_secure` | Response cache (the default). The metadata box (`proxy_cache_index_secure`) holds the status code, stored time, expiry, Content-Type and body size; the body box (`proxy_cache_body_secure`) holds the headers and body. `Set-Cookie` and `Set-Cookie2` are removed from the headers (entries stored by 0.25.0 and earlier may still hold them). With `queueOwnerResolver`, the metadata of a user-scoped response also holds the owner's HMAC (`ownerTag`, or `none` while there is no owner yet; "User-Scoped Responses" in [8]). Keys are the SHA-256 of the normalized URL | Values only (AES-256) | Entries past their stale period and entries beyond `cacheMaxSize` are removed. Deleted, never restored in plain form, when `encryptResponseCache` is switched off |
| `proxy_cache_index`, `proxy_cache_body` | Response cache when `encryptResponseCache` is `false`. Same content and keys as the encrypted pair | None | Same as the encrypted pair. The boxes are compacted after explicit deletion (`clearCache()`, `clearCacheForUrl()`, and `clearExpiredCache()`, which also runs every hour). Eviction beyond `cacheMaxSize` does not compact them, so evicted entries may stay in the file until Hive compacts the box on its own. Moved into the encrypted pair and deleted once `encryptResponseCache` is enabled |
| `proxy_cache`, `proxy_cache_secure` | Response cache of 0.21.0 and earlier, holding the metadata and body in one value. `proxy_cache_secure` is the one written by 0.21.0 with `encryptResponseCache` enabled | `proxy_cache`: none; `proxy_cache_secure`: values only (AES-256) | Moved into the new pair and deleted at startup. With `encryptResponseCache` off, `proxy_cache_secure` is deleted without being moved |
| `proxy_web_storage_secure` | Web storage snapshot received from the page when `enableWebStorageInheritance` is on (see "Web Storage Bridge" in [5]) | Values only (AES-256) | Until the next snapshot overwrites it or `clearWebStorageSnapshot()` removes it. Also deleted when the key is replaced and when the recovery API deletes the key |
| `proxy_web_storage` | Web storage snapshot of 0.25.0 and earlier | None | When `enableWebStorageInheritance` is on, moved into `proxy_web_storage_secure` at startup (not when the encrypted box already holds a snapshot), then emptied, compacted and deleted. When it is off, deleted without opening it |
| `proxy_idempotency` | Idempotency keys that reached the upstream, with the time they were recorded. From 0.26.0 the box key is `h1:` followed by the HMAC-SHA256 of the idempotency key in hex (see "Retention Period" in [6]), so the key the page sent is not stored. Records of 0.25.0 and earlier keep the key as sent (the SHA-256 when over 255 bytes in UTF-8) | None | Keys older than `idempotencyRetention` (24 hours by default) are removed every hour, and the box is then compacted. Records of 0.25.0 and earlier disappear the same way |
| `proxy_port_preferences` | The port last bound for each host. With `queueOwnerResolver` set, also the HMAC of the current owner, a fingerprint of the key, whether a sign-in is being forwarded, and a tag that detects changes (see "Owner of Queued Requests" in [5]) | None | Ports: until the next bind overwrites them. Owner: until it is saved again; a value whose key fingerprint does not match is deleted at startup. The box is compacted whenever the owner record changes |
| `offline_web_proxy.cookie_box_encryption_key` in secure storage | The key of the encrypted boxes, shared by cookies, the queue, the quarantine store, the dropped history, the web storage snapshot (and the response cache when encrypted). The HMAC keys for idempotency keys and owners are derived from it, one per purpose | Kept in secure storage | Until `recoverEncryptedStorage()` deletes it, or a new key replaces it as the decision tables say (see "Decision Tables" in [4]) |
| `proxy_queue`, `proxy_quarantined_requests`, `proxy_dropped_requests`, `proxy_cookies` | Content stored in the clear by 0.14.0 or earlier (cookies: before 0.4.0) | None | Deleted after migration to the encrypted boxes. The old queue, quarantine and dropped-history boxes are emptied before deletion |

- **Deletion and compaction**: Hive deletes logically, leaving deletion frames in the file. The unencrypted boxes (the plain response cache, `proxy_idempotency`, `proxy_port_preferences`) are compacted (`compact()`) after deletions or rewrites as the table says, shortening how long deleted values stay in the file. The plain response cache is compacted only after explicit deletion (`clearCache()`, `clearCacheForUrl()`, `clearExpiredCache()`); eviction beyond `cacheMaxSize` can happen on every store, so it is left to Hive's automatic compaction, and evicted entries may stay in the file until then. A failed compaction is not reported, since the deletion itself succeeded. Neither compaction nor deleting a file guarantees erasure from flash storage
- **Integrity of encryption**: The encrypted boxes carry no MAC (see "Known Limitations" in [4])

### Proxy Target

Relays to the upstream origin server (e.g., https://sample.com). Application requests go to a single origin server. Another origin that only serves resources, such as a CDN, is relayed only when it is listed in `ProxyConfig.mirroredOrigins`.

### Relaying Another Origin (mirroredOrigins)

Resources of an origin listed in `mirroredOrigins` are fetched through the proxy, which puts them on the ordinary cache, offline fallback and warmup paths. The default is empty, and nothing about another origin is touched unless one is listed.

On a screen that loads its UI library from a CDN, the absolute URL in the HTML never passes through 127.0.0.1: the WebView fetches it directly. Caching the HTML and the API responses is not enough, because the screen does not run without the library that renders it.

#### Relay Path

```
/__offline_web_proxy/ext/<scheme>/<host>[:port]/<original path>?<query>

e.g. https://cdn.example.com/npm/lib@1.0.0/dist/lib.js
   → /__offline_web_proxy/ext/https/cdn.example.com/npm/lib@1.0.0/dist/lib.js
```

Keeping the original origin inside the path means a relative URL held by that resource — `url(../fonts/x.woff)` inside a stylesheet, say — still resolves under the same origin.

#### HTML and CSS Rewriting

In a `text/html` or `text/css` response the proxy serves, an absolute URL matching `mirroredOrigins` is rewritten to the relay path.

- In HTML, the targets are `<script src>`, `<link href>`, `<img src>` and the `url()` / `@import` references inside `<style>` elements. A `<link>` counts only when its `rel` names a resource, such as `stylesheet`. Matching is on the attribute names `src` and `href`, so a prefixed attribute such as `data-src` is treated the same way
- In CSS, the targets are `url()` (unquoted, `"` or `'`) and `@import "..."` / `@import url(...)`. The whitespace between `@import` and the quote may be omitted. A URL inside a comment (`/* */`) is left alone, and a string such as `content: "/*"` is not taken for the start of a comment. When a stylesheet loads its font files from another origin through `@font-face { src: url(...) }`, as Google Fonts does, listing both origins makes the fonts available offline too
- The decision reuses the warmup reference scan, so **a rewritten resource is always collected by `warmupCache(followReferences: true)`**
- A relative URL is resolved against the response URL before the decision. Inside HTML or CSS returned from the configured origin it is left alone. Inside a relayed stylesheet, a root-relative URL such as `/img/x.png` is rewritten to the relay path, because left as is it would make the browser ask the configured origin through the proxy. A path-relative URL such as `../img/x.png` already resolves correctly under the relay path and is left alone, which keeps the body, and therefore `integrity`, intact
- Rewriting happens on the way out, not on the way in. The cache keeps the body before rewriting (decompressed when it was gzip), so the online path and the offline path go through the same transformation, and removing an origin from the configuration restores the original URLs even in stored responses
- The body is read and written as `latin1`. The target syntax and URLs stay within ASCII, so the bytes are preserved whatever the document's character encoding is
- Only a 200 response without a `Content-Encoding` is rewritten. A body the upstream compressed with gzip is decompressed first (section [7]). A body that cannot be decompressed, or one compressed with a coding the proxy does not ask for (such as br), cannot be interpreted

#### Relay Behaviour

| Item | Handling |
| --- | --- |
| Method | `GET` and `HEAD` only. Anything else answers `405` and is never queued |
| Origin not listed | Answers `404`. It is never passed through to the configured origin |
| Cache | The cache key is the relayed URL. TTL, stale period and storage eligibility follow the same rules as the configured origin |
| `forceCachePaths` | Matching uses the path the proxy received, so a relay path is listed as `/__offline_web_proxy/ext/**` |
| Cookie | Only jar entries matching the relayed domain are sent. A `Set-Cookie` from the relayed origin is kept under its own domain. A cookie whose scope would also reach the host of the configured origin is not saved ("Acceptance Rules for Upstream Set-Cookie" in [4]). Cookies sent by the WebView are not relayed, and a `Set-Cookie` from the relayed origin is not returned to the WebView, because the WebView would store it as a cookie of the proxy origin and send it with requests to the configured origin too ("Set-Cookie Header" in [14]) |
| `Authorization`, `Origin`, `Referer` | Never sent to a relayed origin |
| Redirect | A `Location` naming the configured origin or a mirrored origin is rewritten to a proxy URL |
| Navigation | `resolveNavigationTarget()` treats a mirrored URL as `inWebView` and reports `ProxyNavigationReason.mirroredOriginUrl` |

#### Configuration Validation

Every entry of `mirroredOrigins` has to be an HTTP(S) origin carrying nothing but scheme, host and port. A value with a path, query, fragment or user info stops startup with `ProxyStartException`. A wrong value would otherwise leave rewriting and relaying silently inactive while everything else kept working.

Matching is exact on scheme, host and effective port. `https://cdn.example.com` covers neither `http://cdn.example.com` nor another host.

The relay path is written by the caller, so these shapes are refused as well.

- A `user@host` authority. Even when the host matches, the value would be sent to the relayed origin as credentials
- An authority naming the proxy itself, which would relay a request back into the proxy and, once nested, grow without bound

#### Limitations

- A URL that JavaScript assembles at runtime cannot be rewritten
- A rewritten URL becomes same-origin with the proxy, so a page that returns a `Content-Security-Policy` has to allow `'self'`
- Subresource integrity is expected to survive for a resource whose body the rewrite leaves unchanged (JavaScript, images, and stylesheets without a URL the rewrite targets), though this has not been measured in a browser. **A stylesheet containing an absolute URL on a listed origin, or a relayed stylesheet containing a root-relative URL, is rewritten, so its bytes change and a `<link>` carrying `integrity` fails the check**
- `srcset`, `<source>`, `url()` inside a `style` attribute and a URL inside a CSS string (such as `content: "url(...)"`) are out of scope, and so is a URL written as a bare string without `url()`, as in CSS `image-set()`
- The scope is any 200 `text/html` or `text/css` response the proxy returns: responses obtained from the upstream and their cached copies, plus the offline response replaced through `offlineFallbackHtml`. `gatewayTimeoutHtml` is answered with 504 and is therefore out of scope, and so is HTML served from `assets/static/`, which is returned earlier as a static resource. A bundled document referencing another origin has to spell out the relay path itself
- `/__offline_web_proxy/ext/` is a namespace the proxy reserves. It is never forwarded upstream, even when `mirroredOrigins` is empty

### Path Pattern Notation Used by Configuration

Every `ProxyConfig` setting that names paths shares one glob notation. Accepting raw regular expressions would let a configuration mistake stall the whole proxy, so the notation is deliberately limited to the following.

| Notation | Meaning |
| --- | --- |
| `*` | Any text within one path segment (never crosses `/`) |
| `**` | Any text, including `/` |
| (no metacharacter) | Exact match |

- Only the path is compared. Query strings and fragments are excluded
- Comparison is case sensitive
- Both the pattern and the path are brought to the same form in the following order before comparing, so that a different spelling of the same resource cannot slip past the login paths (`authResumePaths`), the queue exclusion rules (`queueExcludePaths`) or `forceCachePaths`
  1. Add a missing leading `/`
  2. Drop everything after `;` in each segment (path parameters such as `;jsessionid=...`)
  3. Decode only the `%XX` escapes that stand for unreserved characters (`A-Z a-z 0-9 - . _ ~`), so `%6C` becomes `l`. Other `%XX` escapes stay encoded with their hex digits in upper case (`%2F` never becomes `/`). A `%` not followed by two hex digits is left as it is
  4. Collapse repeated `/` into one
  5. Drop a trailing `/` (except for the root `/`)
- A trailing `/*` or `/**` also matches the path in front of it (`/js/*` also matches `/js` and `/js/`). Because the trailing `/` is dropped before comparing, this keeps the 0.25.0 behavior that `/js/*` matches `/js/`
- `.` and `..` segments are not resolved for matching. A request that hides `.` or `..` behind encoding or the like is refused with `400` before any matching (see "Path Validation" in [2])
- Patterns are compiled once at startup, never per request
- Changed in 0.26.0: up to 0.25.0 the spellings were told apart, so `/api/login` did not match `/api/login;jsessionid=1`, `/api/login/` or `/api/%6Cogin`. From 0.26.0 it matches them. `/js/**` now also matches `/js`

```
/api/registers/auth.json … matches only /api/registers/auth.json (also with ;jsessionid=… or a trailing /)
/js/*                   … matches /js/haori.js but not /js/vendor/haori.js
/js/**                  … also matches /js/vendor/haori.js
```

## [2] Port and Connection Specifications

### Port Management

- **Automatic Assignment**: System automatically selects an available port. Avoids port conflicts
- **Return Value**: Returns the actual port number used when proxy server starts
- **Bind Target**: `ProxyConfig.host` (default `127.0.0.1`). Only loopback (`127.0.0.0/8`, `::1`, `localhost`) is allowed (see "Restricting the Listening Host")

### Security Considerations

- **HTTPS Not Required**: localhost is treated as a secure context by browsers, so HTTP is sufficient
- **External Access Restriction**: Completely blocks access from outside the device by binding to 127.0.0.1
- **Other processes on the device**: Over loopback, other apps and browser pages on the device can also reach the proxy. By default, requests without the secret known only to the WebView are refused (see "Restricting Access")
- **DNS rebinding**: A page on another site can point its own host name at loopback and then reach the proxy. A request whose `Host` header does not name the proxy is refused before the secret check (see "Host Header Matching")

### Restricting Access

The proxy listens on loopback, but a socket generally cannot tell which process a request came from. Without the secret check, other apps and browser pages on the device can reach the proxy, and on the forwarding path the proxy sends their requests upstream with the sessions in its Cookie Jar. `ProxyConfig.requireAccessToken` therefore defaults to `true` and refuses every request that lacks a secret known only to the WebView (the default was `false` up to 0.25.0). Set it to `false` only where no other app or page on the device can reach the proxy, such as in tests.

- **Secret**: On every `start()`, the proxy generates 32 cryptographically random bytes encoded as base64url without padding (43 characters) and returns them from `OfflineWebProxy.accessToken`. A rebind by automatic recovery keeps the value. It is `null` while stopped and after a failed start. It is never returned over HTTP
- **How it is received**: A request is allowed when either the cookie `__offline_web_proxy_token` (`OfflineWebProxy.accessTokenCookieName`) or the header `X-Offline-Web-Proxy-Token` (`OfflineWebProxy.accessTokenHeaderName`) matches. When several cookies share the name, one match is enough. The comparison runs in constant time
- **Refusal**: `403` (`text/plain`, `Cache-Control: no-store`). No CORS headers are attached and the request is not counted in the statistics. It is still written to the request log (a `GET` to the status endpoint is left out, as before)
- **Covered**: The forwarding path, bundled assets, the mirrored-origin path, the WebStorage bridge, the status endpoint and the administrative endpoints
- **Exempt**: Only `GET` / `HEAD` on `healthCheckPath`, because it returns no information and `probe()` and external liveness checks rely on it
  - The path must match exactly, as the router matches it. A path with a trailing `/` is checked. Repeated leading slashes are collapsed into one before the check, so `//__offline_web_proxy/health` is treated as the health check
  - A CORS preflight (`OPTIONS`) sends no cookies and is refused, including one to `healthCheckPath`
  - Requests the proxy sends upstream by itself, such as `warmupCache()`, do not go through this path
- **Removal**: Whatever the setting, the secret cookie and header are removed after the check. They are never forwarded upstream or to a mirrored origin, stored in the queue, or resent
  - A cookie of the same name in the upstream response's `Set-Cookie` is not passed to the WebView, so the upstream cannot overwrite the secret there. The proxy still stores it in the Cookie Jar as the upstream's own cookie and sends it upstream on later requests
- **What the app does**: The check is on by default, so before the WebView loads its first page, put the value as an **HttpOnly** cookie on the proxy origin (`baseUri`) with the platform cookie manager (Android's `CookieManager`, `CookieManager.setCookie` of `flutter_inappwebview`, and so on). HttpOnly keeps scripts on the same origin from reading it. Loading without it gets `403` for every request except the health check. After calling `start()` again, put the new value before loading
  - `WebViewCookieManager.setCookie` of `webview_flutter` cannot set HttpOnly. If you use it, assume that scripts on the page can read the value
  - Cookies are kept per host. If the WebView uses both `127.0.0.1` and `localhost`, put one on each
  - Cookies do not distinguish ports. A rebind that changes the port needs no new cookie, but the secret is also sent to any other server on the same host
  - With `SameSite=Strict`, the cookie is not sent when a page on another site navigates to the proxy. Navigations back from another site, such as the redirect or `form_post` of an external login, then get `403` as well. Even with `Lax`, a cross-site `POST` does not carry it. Choose the setting that fits the navigations the pages use
  - A request that sends no cookies, such as `fetch` with `credentials: "omit"`, gets `403` unless it carries the header
- **Remaining risk**: Scripts running in the WebView, including third-party scripts, reach the proxy as same-origin requests that carry the secret. Anyone with root on the device or a WebView debugging connection is not stopped either

### Restricting the Listening Host

- `ProxyConfig.host` must be `localhost` (case-insensitive), an IPv4 address in `127.0.0.0/8` (such as `127.0.0.1` or `127.0.0.2`) or the IPv6 `::1`. Anything else (`0.0.0.0`, `::`, a device address such as `192.168.1.10`, a name with a trailing dot such as `localhost.`, or another host name) makes `start()` throw `ProxyStartException`
- The proxy sends requests upstream with the secret cookie and the sessions in its Cookie Jar, so it accepts no request from outside the device. There is no setting to lift this restriction (up to 0.25.0 any address could be used)

### Host Header Matching

- For every request, including the health check (`healthCheckPath`), the proxy checks that the `Host` header names the proxy itself. This runs before the secret check
- **Host name**: Must be one of `ProxyConfig.host`, `127.0.0.1`, `localhost` and `[::1]`, compared case-insensitively. IPv6 is compared in its bracketed form (`[::1]:8080`); another spelling such as `[0:0:0:0:0:0:0:1]` does not match. A name with a trailing dot (`localhost.`) is a different name and does not match. With `ProxyConfig.host` set to `127.0.0.2`, `127.0.0.2` matches too
- **Port**: Must equal the port in use (`OfflineWebProxy.port`). Because a rebind can change it, every request is compared with the local port of the connection it arrived on (so that a request arriving between the start of listening and the recording of the port is compared correctly). A `Host` without a port matches only while the port in use is 80
- A request with no `Host` header, several of them, or a malformed one (an empty or non-numeric port, an IPv6 address without brackets, and so on) does not match
- When the request line carries an absolute URL (`GET http://evil.example/ HTTP/1.1`), the host and port of that URL are checked by the same rules. One with user info (`http://u:p@127.0.0.1:8080/`) does not match either
- A request carrying `X-Forwarded-Host` or `X-Forwarded-Proto` never matches, whatever the value. dart:io builds the request URL by pasting these values into the `scheme://host` position as they are, so a value with a path or user info (such as `X-Forwarded-Host: 127.0.0.1:8080/injected`) would rewrite the path the proxy matches, the path and query passed upstream, and the URL in events. The WebView never sends these headers (the other headers that claim the requester are not refused; they are only kept from the upstream; see "Headers That Claim the Requester" in [14])
  - When shelf cannot accept the URL dart:io built, for example because the value contains `#`, shelf answers `400` before any middleware runs
- **Refusal**: `403` (`text/plain`, `Cache-Control: no-store`). No CORS headers are attached, and the request is counted in neither the statistics nor the events. It is still written to the request log

### Path Validation

- While parsing the request line, dart:io resolves `.` and `..` segments separated by `/` (including those written as `%2E`) and never goes above the root. It also re-encodes a `%` not followed by two hex digits as `%25`
- By contrast, `..%2F`, `%2E%2E%2F`, `%5C..` and `..%5C`, which encode the separator, and `..;` with a path parameter arrive unresolved. If the upstream server decodes them or strips the `;` part before resolving, they point at a different resource from the path the proxy matched (internal endpoints, `queueExcludePaths`, `authResumePaths`, and so on)
- After Host header matching and the secret check, and before the router, the proxy therefore decodes `%XX` in each segment, splits the result on `/` and `\`, and refuses with `400` (`text/plain`, `Cache-Control: no-store`) a request in which any part (ignoring anything after `;`) is `.` or `..`. A `%` not followed by two hex digits is refused as well
  - The `%` check (`malformedPercentEncoding`) is defense in depth. It normally never fires, because dart:io turns a stray `%` into `%25` before the proxy sees it
- A refusal raises `errorOccurred` (`phase: requestPath`, `reason` set to `dotSegment` or `malformedPercentEncoding`, and `method`). It is not counted in the statistics
- **Middleware order**: Request log → Host header matching → secret check → path validation → CORS → statistics. A request without the secret gets `403` whatever its path and raises no such event, so another app on the device without the secret cannot flood `errorOccurred`
- A path that encodes a separator without a `.` or `..` part, such as `a%2Fb` or `%5Cb`, is accepted and passed upstream still encoded
- Decoding works byte by byte, so this check never refuses a path for being invalid UTF-8. A path containing invalid UTF-8 (such as `%82%A0`) is, however, answered with `400` by shelf before any middleware runs (no `errorOccurred` is raised in that case)
- Differences in interpretation when the upstream decodes more than once (decoding a double-encoded value, treating `%5C` as a path separator, and so on) are outside the scope of this validation

### CORS Headers

- By default (`ProxyConfig.addCorsHeaders: false`), the proxy adds no CORS headers. Pages in the WebView share the proxy's origin and do not need them (up to 0.25.0 the default was `true`, which added `Access-Control-Allow-Origin: *` for every origin)
- With `true`, the proxy adds CORS headers to responses other than the internal endpoints, only for the origins listed in `ProxyConfig.corsAllowedOrigins`
  - Only when the request's `Origin` matches an entry does the proxy return that `Origin` value in `Access-Control-Allow-Origin`, together with `Access-Control-Allow-Methods` and `Access-Control-Allow-Headers`. A request from another origin, or without `Origin`, gets none of them
  - Because the answer depends on `Origin`, responses carry `Vary: Origin`, including those to requests that did not match. When the upstream returned `Vary`, `Origin` is appended to it (left as is when it already contains `Origin` or `*`)
  - Only when the list is `['*']` does the proxy return `Access-Control-Allow-Origin: *` to every request. `Vary` is not added in that case
  - `Access-Control-Allow-Credentials` is never added
  - A header of the same name returned by the upstream takes precedence
- Each entry of `corsAllowedOrigins` is an `http` / `https` origin without a path, query, fragment or user info (for example `https://app.example.com` or `http://localhost:8080`), or `'*'` alone. Scheme and host are compared case-insensitively, and a default port (80 for `http`, 443 for `https`) matches whether or not it is written. A trailing `/` alone is allowed
- `start()` throws a `ProxyStartException` when
  - `addCorsHeaders` is `true` and `corsAllowedOrigins` is empty
  - `corsAllowedOrigins` contains a value that is not an origin, or mixes `'*'` with other values (checked even while `addCorsHeaders` is `false`)
- **Interaction with the secret check**: While `requireAccessToken` is enabled (the default), a page on another origin normally cannot send the secret (except when, in the same WebView, it can send the secret cookie with `credentials: 'include'`), and a preflight (`OPTIONS`), which carries no cookies, is refused with `403` as well. The secret is checked before CORS headers are added, so that `403` carries no CORS headers. `Access-Control-Allow-Headers` does not list `X-Offline-Web-Proxy-Token`, and `Access-Control-Allow-Credentials` is never added. CORS headers therefore only take effect with `requireAccessToken: false`. See "Restricting Access" for the risk of disabling it
- **CORS headers of the upstream**: CORS headers returned by the upstream itself (such as an `Access-Control-Allow-Origin` that reflects the request's `Origin` together with `Access-Control-Allow-Credentials: true`) are outside the proxy's control and are passed through regardless of the setting. When the upstream returns such headers, a page on another origin may still read the proxy's responses even with the default settings (while `requireAccessToken` is enabled, the secret check refuses a page on another origin that cannot send the secret cookie; a page on another origin in the same WebView that can send the cookie with `credentials: 'include'` passes the check)

### Health Monitoring

- The proxy exposes a health check endpoint. The default path is `/__offline_web_proxy/health` and can be changed with `ProxyConfig.healthCheckPath`.
- Health checks accept only `GET` and `HEAD` and are answered with `204 No Content` and `Cache-Control: no-store`. Any other method is handled through the normal proxy path.
- `healthCheckPath` must be a fixed path starting with `/`. Values containing route parameter syntax (`<`, `>`), `?`, `#`, or whitespace are rejected at startup with `ProxyStartException`. An empty value falls back to the default path.
- Health check requests are never forwarded upstream and are excluded from cache, queue, cookie processing, and statistics counters.
- Only a request that the router hands to the health check, status or administrative handler — one whose method and path match the router's registration — is treated as an internal endpoint and kept out of the statistics and CORS headers. The web storage bridge (`/__offline_web_proxy/web_storage` and below) is the exception: it is never forwarded upstream, whatever the setting and method, so it is always treated as an internal endpoint (see "Web Storage Bridge" in [5]). Of those, only `GET` / `HEAD` health checks and `GET` status requests are also left out of the request log. A `POST` to the status path and administrative paths or methods that are not registered are handled as the forwarding path, as the router does, and are counted in the statistics, given CORS headers and written to the request log.
- Repeated leading slashes in the path (`//__offline_web_proxy/status`, for example) are collapsed into one before routing. The router, the access token check, the statistics and forwarding all see the collapsed path. Because dart:io parses the first segment of `//X/...` as a host name, its letter case may not be preserved.
- `probe()` sends a request to the health check path on the currently bound port and reports the server as running only when `204` is received. The default timeout is 2 seconds. Connection failure, timeout, and unexpected status are all treated as not running.
- `isRunning` only returns the internal flag and does not guarantee that the socket actually responds. Use `probe()` to verify actual responsiveness.
- To reproduce the "dead socket" state, `closeServerSocketForTesting()` is provided as `@visibleForTesting`. It closes only the socket without changing internal state and is not intended for production use.

### Dead Socket and Automatic Recovery

Device suspension or process resume can leave the socket unresponsive even though the internal flag still reports running. This specification calls that state a "dead socket".

- `ensureRunning()` runs `probe()` and rebinds the server only when the probe fails. Cache, queue, and cookie storage stay open.
- Port selection order on rebind:
  1. `ProxyConfig.port` (when greater than 0, only this port is attempted)
  2. The previously bound port
  3. `ProxyConfig.preferredPort`
  4. Automatic assignment (0)
- When the rebound port differs from the previous one, the result reports `portChanged` as `true`.
- `ensureRunning()` does not know which URL the app is displaying, so `reloadUri` is always `null`. When the port changed, read `portChanged` and `port` and let the app compose the URL to load.
- `ensureRunning(force: true)` rebinds regardless of the probe result.
- When called before `start()`, no rebind is attempted and `cause` is reported as `notStarted`.
- A successful recovery emits the `serverRecovered` event; a failed recovery emits `serverUnavailable`.
- `downtimeMs` in the result and the event is set only when `downtime` was supplied to that call. It is never carried over to other recovery results. The `lastDowntimeMs` diagnostic keeps the most recently supplied value.

Figure: Recovery decision flow

```mermaid
flowchart TD
    A[Recovery requested] --> B{Started?}
    B -- No --> C[notStarted]
    B -- Yes --> D{force set?}
    D -- No --> E{probe returns 204?}
    E -- Yes --> F[healthy]
    E -- No --> G{Within rebind limit?}
    D -- Yes --> G
    G -- No --> H[recoveryFailed / serverUnavailable]
    G -- Yes --> I[Wait, then rebind]
    I -- Success --> J[socketDead / serverRecovered]
    I -- Failure --> H
```

### Recovery Attempt Throttling

- Only one recovery runs at a time. Concurrent requests share the result of the in-flight recovery.
- Wait time for consecutive failures increases as 0, 1, 2, 5, 10 seconds and stays at 10 seconds afterwards.
- Rebinds are limited to 5 per minute by default. Exceeding the limit skips the rebind and returns `recoveryFailed`. The limit is configurable with `ProxyConfig.maxRestartAttemptsPerMinute`.
- A successful recovery resets the consecutive failure count and the wait time.
- Setting `maxRestartAttemptsPerMinute` to zero or less disables rebinding entirely and always returns `recoveryFailed`.
- Recovery and shutdown are mutually exclusive. When `stop()` completes first the recovery is aborted and `recoveryFailed` is returned; when the rebind completes first the following `stop()` reliably closes the socket and the background timers. No rebound socket or timer is ever left running after shutdown.
- `stop()` resets only the recovery control state (attempt history, consecutive failure count, in-flight recovery). Diagnostics such as the rebind count and the last recovery cause are reset on the next `start()`.

### Stale Port URL Rewriting

An app restart or automatic port assignment can leave the WebView holding a URL whose port differs from the current one.

- `resolveReloadUri(String lastUrl)` returns the URL rewritten to the current port when the target URL uses a loopback host (`127.0.0.1` or `localhost`) and only the port differs. Path, query, and fragment are preserved.
- When the port already matches the current port, the URL is returned unchanged.
- The rewritten host is normalized to `ProxyConfig.host`. A URL held with the `localhost` spelling is aligned to the configured host spelling.
- Only ports this instance has bound since startup, the persisted previously bound port, and `ProxyConfig.preferredPort` (when greater than zero) are eligible for rewriting. This keeps navigation to other local servers on different ports intact.
- `null` is returned for non-loopback hosts, non-`http` schemes, unparsable strings, ports outside the eligible set, and while the server is stopped (current port unknown).
- The navigation APIs (`resolveNavigationTarget`, `recommendMainFrameNavigation`, `recommendNewWindowNavigation`) also treat a loopback URL that differs only by port as `ProxyNavigationReason.stalePortUrl` and recommend loading (`loadProxyUrl`) the proxy URL rewritten to the current port.

### Recovery from WebView Errors

- `recoverFromWebResourceError()` evaluates the failing URL reported by the WebView and attempts recovery only when one of the following holds:
  - The failing URL host and port match the current proxy
  - The failing URL uses a loopback host and only the port differs from the current port
- For any other URL (upstream server or external site) no recovery is attempted and `cause` is reported as `unrelated`. A missing `failingUrl` also yields `unrelated`.
- `errorCode` and `isMainFrame` are only recorded as diagnostics and are not used to decide whether to recover.
- When recovery was attempted, `reloadUri` carries `failingUrl` rewritten to the current port. The same URL is carried even when the port did not change. It is `null` when recovery was not possible.
- This API returns no end-user message. Presenting information to the end user is the responsibility of the host app.

### App Lifecycle Integration

- `ProxyLifecycleGuard` is registered as a `WidgetsBindingObserver` and runs `ensureRunning()` when the app transitions to `resumed`.
- `onRecovered` is invoked only when a rebind happened. It is not invoked when `probe()` succeeds.
- `onFailed` is invoked when recovery was not possible. Nothing happens when it is omitted.
- The time of the transition to `paused` is retained, and the elapsed time until `resumed` is recorded as `downtimeMs` in events and diagnostics.
- When `currentUrlProvider` is supplied, `reloadUri` after recovery is that URL rewritten to the current port. When it is omitted and the port did not change, `reloadUri` is `null`.
- This library never reloads the WebView. The host app performs the load using the `reloadUri` supplied to `onRecovered`. When `reloadUri` is `null`, the host app reloads the current URL itself.

### Periodic Health Check

- When `ProxyConfig.healthCheckInterval` is greater than zero, `probe()` runs at that interval and recovery is attempted on failure. The default is zero (disabled).
- The responsiveness-check timeout for the periodic check follows `healthCheckInterval`, clamped between 500 milliseconds and 2 seconds.
- Timers are assumed not to fire while the app is in the background, so recovery after a long idle period relies primarily on the `resumed` check performed by `ProxyLifecycleGuard`.

### Keep-Alive and Idle Timeout

- The internal HTTP server idle timeout is configured with `ProxyConfig.serverIdleTimeout` (default 120 seconds).
- Keep-alive connections that receive no request within the configured time are closed by the server.

## [3] Static Resource Detection

### Detection Logic

At startup, the proxy scans `AssetManifest.json` and builds a static-resource index from files under `assets/static/` that are declared in `pubspec.yaml`. Only URLs present in that index are treated as proxy-local static resources, while ordinary same-origin URLs that are not indexed continue to resolve upstream or through proxy URL conversion. If the manifest cannot be loaded in the current runtime, the proxy continues startup with an empty static-resource index.

### Indexing Rules

Mapping between local assets and proxy URLs:

```
Local asset: assets/static/app.css
           ↓
Indexed at startup as: /app.css
           ↓
Request: http://127.0.0.1:8080/app.css
           ↓
Classification: static resource
           ↓
Serve the bundled asset with 200
```

### Serving Rules

- **Methods**: `GET` and `HEAD` only. An update request on the same path is not treated as static and is forwarded upstream
- **Content-Type**: Derived from the file extension
- **ETag**: The first 16 hex digits of the asset's SHA-256. A matching `If-None-Match` is answered with `304`
- **Cache-Control**: `no-cache`, so the WebView revalidates every time; an app update replaces the asset
- **When the asset cannot be read**: The proxy does not answer `404`; it falls back to forwarding the request upstream
- **Marker header**: `X-Static-Resource: true` is always attached
- **ETag computation**: Bundled assets do not change while the process runs, so the first computation is kept per asset key
- **HEAD limits**: No body is returned, so `Content-Length` is 0. Range requests are not supported

### URL Normalization Processing

- **Slash Compression**: Convert `//` to `/`
- **Relative Path Resolution**: Properly resolve `../` and `./`
- **Index-Based Classification**: Treat only URLs present in the startup index as static resources
- **Ordinary URL Priority**: Prefer upstream resolution for `.js`, `.css`, and image URLs when they are not in the static-resource index

### Processing Flow

1. At startup, read `AssetManifest.json` or the runtime-equivalent manifest and convert files under `assets/static/` into proxy URLs
2. Normalize the incoming request URL
3. If the method is `GET` / `HEAD` and the URL is in the index: Serve the bundled asset (fall through to 4 when it cannot be read)
4. Otherwise: Proxy forward to upstream or resolve as a proxy URL

### Performance Optimization

- **Startup Index**: Build and keep the `assets/static/` index in memory at startup
- **Content-Type Cache**: Cache Content-Type determination results based on extensions

### Security Measures

- **Path Restriction**: Only URLs derived from files under `assets/static/` are treated as proxy-local static resources
- **Misclassification Prevention**: Prefer upstream forwarding for URLs that are not present in the startup index instead of relying on file extensions alone
- **Path Traversal Prevention**: What gets served is decided by an exact match against the startup index. The request path is never joined onto a filesystem path, so a URL containing `../` simply misses the index and falls through to upstream resolution

### Automatic Content-Type Detection

Automatic Content-Type setting based on extensions:

```
.html → text/html; charset=utf-8
.css  → text/css; charset=utf-8
.js   → application/javascript; charset=utf-8
.json → application/json; charset=utf-8
.png  → image/png
.jpg  → image/jpeg
.woff2 → font/woff2
(Others) → application/octet-stream
```

## [4] Cookie Jar Persistence and Protection

### Storage Strategy

- **Persistence Required**: Persist all cookies in file-based storage. Retain even after app restart
- **Encryption**: Encrypt and save cookie data using AES-256 (box `proxy_cookies_secure`). Only the values are encrypted; the keys (domain, path, name and so on) stay in the clear
- **Key Management**: Store the encryption key in secure storage (`offline_web_proxy.cookie_box_encryption_key`) and share it with the encrypted queue, quarantine and dropped-history boxes (section [5])
- **Legacy Plain Box**: Migrate the legacy plain `proxy_cookies` box once, in stage 1 of storage initialization. A cookie whose key already exists in the encrypted box is not copied, so a newer session is never overwritten by an old value. When the legacy box cannot be read, copied or deleted, `CookieOperationException` (`operation: migrateLegacy`) is raised, which `start()` carries as the `cause` of a `ProxyStartException` and cookie APIs as the `cause` of a `CookieOperationException`
- **Key Loss Handling**: The boxes are checked against the key before they are opened. When only the cookie box has a problem, the cookie box is discarded and startup continues, and the user must sign in again. When a queue, quarantine or dropped-history box has a problem, startup fails without deleting anything (see "Encryption Key Management and Verification")
- **Memory Cache**: Cache cookies loaded from files in memory for fast access

### Encryption Key Management and Verification

Hive treats a CRC mismatch in the first frame of an encrypted box opened with the wrong key as corruption and truncates the file. The proxy therefore reads the files of the encrypted boxes (cookies, queue, quarantine, dropped history) without opening them, checks them against the key, and follows the decision tables to open them as they are, discard the cookie box, or fail startup. The encrypted response cache (`encryptResponseCache`) is not checked. Its responses can be fetched again, so a mismatched cache is left to Hive to truncate, and it is deleted when the key is regenerated and when the recovery API deletes the key (section [16], "Encrypting the Response Cache").

#### Serialized Initialization

Storage initialization runs in two stages, inside one serialization shared by every proxy instance in the isolate, so that concurrent cookie API calls right after a fresh install never generate two keys or open a box twice. The work of each stage and the APIs that run it are as follows.

| Stage | Work | Run by |
| --- | --- | --- |
| Stage 1 (key) | Locate the storage, read and verify the key, generate the key and discard the cookie box as the decision tables say (deleting the encrypted response cache when the key is regenerated), open the cookie box, migrate the legacy plain cookie box | `start()` and cookie APIs (callable before startup and after `stop()`) |
| Stage 2 (business data) | Open the web storage and idempotency boxes and the encrypted queue, quarantine and dropped-history boxes, migrate the legacy plain boxes (section [5]) | `start()` only |

- A failed stage closes the boxes it opened, is not shared, and is retried by the next call. The result of stage 1 (the cookie box) stays usable after stage 2 fails
- `stop()` discards the results of both stages, so a cookie API called after `stop()` and the next `start()` check again from stage 1
- Cookie APIs report an initialization failure as a `CookieOperationException` whose `cause` is the original exception
- Only calls within one isolate are serialized, and using several instances at the same time is not supported (see "Instances and Isolates" in [17])
- The response cache is not opened in stage 2 but in the background after `start()` ("When the Cache Is Opened" in [8]). Choosing plain or encrypted storage as `encryptResponseCache` says, and moving or deleting it when the setting changed, also happen then

#### Storage Location and Content

- **Location**: Open the plain port preference box (`proxy_port_preferences`) and use the parent directory of its file as Hive's storage directory. Hive does not expose that directory, and the proxy skips `Hive.initFlutter()` when adapter 0 is already registered, so the directory can differ from the one path_provider reports
- **Box with content**: `<box name>.hive` in that directory (or `<box name>.hivec` when there is no `.hive`) larger than 0 bytes. A box with only a `.lock` file, or with an empty file, has no content

#### Key States

The result of reading the key from secure storage is classified as follows.

| State | Condition | `StorageIntegrityFailure` |
| --- | --- | --- |
| Temporarily unavailable | `isCupertinoProtectedDataAvailable()` returns `false` on iOS / macOS, for example while the device is locked. Neither a `null` read nor a read error is used for the decision then. A `null` return (platforms other than iOS / macOS), or a failure to obtain the value, counts as available | `temporarilyUnavailable` |
| Unreadable | The read throws | `keyUnreadable` |
| Missing | The read returns `null` | `keyMissing` |
| Invalid | Empty once ASCII whitespace is removed, not Base64, or not 32 bytes. The value itself is wrong, so it is not reread | `keyInvalid` |
| Present | Anything else | — |

- The stored value is read as Base64 after removing ASCII whitespace (spaces, tabs, line feeds, carriage returns and so on, including a trailing newline). A key registered by hand with a trailing newline is therefore Present
- The error for an invalid key (`error` and `cause` of `StorageIntegrityException`) is `FormatException('Invalid encryption key encoding')`, or a `FormatException` about the length, and never holds the key string or a position in it. `StorageIntegrityException.toString()` never shows the key string either

#### Rereading the Key

Only when an encrypted box has content and the first read is missing or unreadable, the key is reread up to three times, 500 milliseconds apart. Without content nothing can be lost, so the key is not reread.

- A value read even once (including an invalid one) is used for the decision
- Only when every read gives the same result (all `null`, or all errors) is the state considered persistent
- When the results mix `null` and errors, or the state turns temporarily unavailable during the rereads, the key is treated as temporarily unavailable

#### Checking an Encrypted Box

With the key present, each encrypted box with content is checked as follows.

1. **First frame**: Compute the CRC32 of the first frame starting from the value derived from the key (the same value as Hive's `HiveAesCipher.calculateKeyCrc()`) and compare it with the CRC stored in the frame. On a match the rest of the file is not scanned (a first frame larger than 1 MiB is checked in a separate isolate that reads the whole file)
2. **Scan**: When the first frame does not match, or is incomplete (its length field exceeds the rest of the file), search the whole file for a frame that matches the key
   - CRCs are computed only at positions that fit Hive's frame structure: a string key of 1 to 255 bytes, made of digits and `-` only for the queue, quarantine and dropped-history boxes, or of ASCII only for the cookie box. Migration keeps keys, so the 13-digit and 16-digit keys from before v0.11.0 are also candidates
   - The scan runs in a separate isolate so the UI isolate is not blocked
   - It is never cut off by byte count, so the result does not depend on device speed. As a safety net for abnormal cases there is only a time limit (10 seconds per box, excluding reading the file and starting the isolate). The four boxes are checked one after another
3. **Result**: One of the following

| Result | Condition | `StorageBoxCheckResult` |
| --- | --- | --- |
| No content | The file is missing or empty | `empty` |
| Match | The first frame matches the key | `match` |
| No mismatch | The first frame is incomplete and no frame matches the key. Treated as a box that stopped during its first write (Hive truncates it on open) | `noMismatch` |
| Mismatch | The first frame does not match the key and no frame matches | `mismatch` |
| Corrupted | The first frame does not match, but a later frame does. The key is right and the head of the box is damaged | `corrupted` |
| Aborted | The scan exceeded the time limit | `aborted` |
| Not verified | Not checked because no usable key exists (the box has content) | `notVerified` |

"Fine" below means no content, match or no mismatch.

#### Decision Tables

When no encrypted box has content:

| Key | Action |
| --- | --- |
| Temporarily unavailable | Fail startup (`temporarilyUnavailable`) |
| Present | Open as is |
| Missing, invalid or unreadable | Write a new key (the encrypted business boxes are empty, so nothing is lost; the encrypted response cache is deleted). If the write fails, fail startup (`keyWriteFailed`) without creating any box |

When an encrypted box has content:

| Key | Queue, quarantine and dropped-history boxes | Cookie box | Action |
| --- | --- | --- | --- |
| Temporarily unavailable (including by the rereading rules) | Any | Any | Fail startup (`temporarilyUnavailable`). Delete nothing |
| Present | All fine | Fine | Open as is (an ordinary update from 0.14.0 takes this row or the "Present" row of the table above) |
| Present | All fine | Mismatch, corrupted or aborted | Discard the cookie box and continue. Notify |
| Present | At least one mismatch, corrupted or aborted | Any | Fail startup (`keyMismatch`, `corrupted` or `verificationAborted`, preferred in that order). Delete nothing |
| Invalid, or missing or unreadable after rereading | All without content | With content | Write a new key, then discard the cookie box and continue. Notify. If the write fails, fail startup (`keyWriteFailed`) without deleting anything |
| Invalid, or missing or unreadable after rereading | At least one with content | Any | Fail startup (`keyInvalid`, `keyMissing` or `keyUnreadable`). Delete nothing |

- A corrupted queue, quarantine or dropped-history box is not repaired at startup, because repairing it loses the records at its head. It is rebuilt by the recovery API after the user confirms
- The cookie box alone is discarded and startup continues because losing cookies only costs a sign-in, and an app should not stop starting just because the package was upgraded. Up to 0.14.0, a missing key with a cookie box left behind failed startup

#### Discarding the Cookie Box

- Discarding the cookie box raises `ProxyEventType.cookieStorageDiscarded` with the `StorageIntegrityFailure` name in `data['reason']`
- When the check finds no problem but Hive still cannot open the cookie box, or the box holds a value that cannot be read as a cookie (a record in the middle is broken), the box is discarded as `corrupted` and startup continues. The key and the other encrypted boxes are kept
  - This covers records written by 0.21.0 and earlier with a key over 255 bytes in UTF-8. Hive writes the key length in a single byte, and a release build, where asserts are off, wrote the overflowed length as is, so the next start could not open the box
  - The CRC is valid, so Hive does not truncate the box as damaged and reads the rest of the key as the value. The result depends on the first byte of the decrypted value: the open fails with `HiveError`, `RangeError` and so on, or the box opens with a value of another type. Every failure other than a file that cannot be opened (`FileSystemException`), and every value the proxy never writes, is therefore treated as damage
  - Hive also reports the failed open as an unhandled error in the zone, even after the proxy catches it
  - A plain cookie box from before 0.4.0 (`proxy_cookies`) that cannot be opened for the same reason is not covered and still fails startup, since that version could not start in that state either
- The discard happens inside `start()` or a cookie API called before `start()` or after `stop()`. Events are broadcast, so an app that subscribes later never receives it
- After startup, `ProxyDiagnostics.lastCookieStorageDiscardedAt` and `lastCookieStorageDiscardReason` report it (per instance)
- Deletion by the recovery API raises no `cookieStorageDiscarded` and leaves the diagnostics unchanged
- Cookies restored by `restoreCookies()` before startup stay in the new box even when that call discarded the old one

#### Startup Failure

- `start()` throws `StorageIntegrityException`, a subclass of `ProxyStartException`, without wrapping it. Cookie APIs carry it as the `cause` of a `CookieOperationException`
- `failure` holds the kind, `boxResults` the check result of every encrypted box (the cookie box included), and `error` the original error, such as the one thrown while reading the key (errors that are not `Exception`s included)
- Nothing has been deleted. Retry `start()` later on `temporarilyUnavailable` and `keyWriteFailed`. For the other kinds, when retries keep failing, call the recovery API after the user confirms
- The exception is thrown before the storage is opened, so after such a failed startup `getStats()` reports zero for the queue, quarantine and dropped-history counts

#### Recovery API

The app calls `recoverEncryptedStorage()` after the user confirms.

- **Preconditions**: While any proxy in the isolate is running or starting, nothing is done and `proxyActive` is returned. The recovery runs inside the same serialization as initialization, so it never overlaps an initialization started by a cookie API
- **Overlap with startup**: A `start()` called after the recovery has begun checking waits for the recovery to finish, then redoes storage initialization from stage 1
- **Decision**: Right before deleting anything, the key is reread and the boxes are checked, with the same time limit as `start()`

What the recovery does:

| Situation | Action | Result |
| --- | --- | --- |
| The key is temporarily unavailable (including by the rereading rules) | Nothing | `rejection: temporarilyUnavailable` |
| The key is present and no queue, quarantine or dropped-history box is mismatched, corrupted or aborted | Nothing (`start()` discards a problematic cookie box on its own) | `rejection: startWillSucceed` |
| The key is present and a queue, quarantine or dropped-history box is mismatched, corrupted or aborted (the cookie box is handled by the same rules) | Keep the key and handle each box (table below) | `performed: true` |
| The key is invalid, or missing or unreadable after rereading, and a queue, quarantine or dropped-history box has content | Delete every encrypted box (cookies, queue, quarantine, dropped history, the encrypted response cache and the web storage snapshot), then the key | `performed: true`, `keyDeleted: true` |
| The key is invalid, or missing or unreadable, and no queue, quarantine or dropped-history box has content | Nothing | `rejection: startWillSucceed` |

- A startup that failed because the key could not be written (`keyWriteFailed`) also gets `startWillSucceed`, since there is no box to delete. Retry `start()` later

Each box is handled as follows when the key is present. Aborted and corrupted boxes are scanned again, with a limit of 2 minutes per box, in the files as they are after the boxes are closed, before deciding. When scanning any box again takes longer than 2 minutes, nothing is deleted or rebuilt and `rejection: verificationTimedOut` is returned (so that an abnormally large file cannot keep the recovery API from returning; retry once the device is less busy).

| Check result | Handling | Reported in |
| --- | --- | --- |
| Mismatch | Delete | `deletedBoxes` |
| Corrupted | Rebuild without the bytes before the first frame that matches the key. Only the records at the head are lost, and how many is unknown | `rebuiltBoxes` |
| Aborted, and no mismatch on the second scan | Truncate to 0 bytes. No record matches the key and Hive would truncate the box on open anyway, so nothing is lost (left as is, the retried `start()` would abort again) | `rebuiltBoxes` |
| Fine (with content) | Keep | `keptBoxes` |

- An aborted box that turns out mismatched or corrupted on the second scan follows the corresponding row
- **Rebuild procedure**: Write the part to keep to `<box name>.hivec`, flush it to disk, and rename it over `<box name>.hive`. The original `.hive` stays until it is replaced. Hive deletes the `.hivec` when it opens a box that has a `.hive`, so a rebuild interrupted before the rename leaves the original box in use
- **Closing boxes**: All proxy boxes are closed before deleting or rebuilding, including an encrypted box opened by another instance. A leftover `.hivec` of an encrypted box that also has a `.hive` is deleted after closing
- **Unexpected failures**: An unexpected failure, such as a box file or the key that cannot be deleted, throws `StorageRecoveryException`
- **Rerunning**: Running an interrupted recovery again carries out the rest and leaves the files as a completed first run would. The result differs: boxes already deleted or rebuilt by an earlier run are not in `deletedBoxes` or `rebuiltBoxes`. When, on the path for an unusable key, only deleting the key failed after the encrypted boxes were deleted, the rerun returns `startWillSucceed` (the next `start()` replaces the unusable key)
- **Legacy plain boxes**: Never deleted; they can be read without the key and are migrated by the next `start()`. After the key is deleted, the next `start()` generates a key, so that migration becomes the deferred migration of section [5]
- **Afterwards**: The shared initialization results are discarded, so `start()` can be called without restarting the process
- **Counts**: The number of encrypted records cannot be read and is not returned. After startup fails with `StorageIntegrityException`, `getStats()` reports zero, so it must not back a confirmation screen

#### Known Limitations

- **No MAC**: Hive encrypts each value with AES-256-CBC but adds no message authentication code (MAC). The frame CRC only detects accidental damage; tampering is not detected as such. Someone who can rewrite the files can make a value unreadable, or make it decode block by block into a different value. The key is kept in secure storage, and the files rely on the app sandbox for protection. The owner record in the port preference box is not encrypted, so it carries its own HMAC tag to detect changes (see "Storing Owners" in [5])

#### Dependency on Hive's Internal Format

Checking the first frame, scanning, rebuilding and the stored-order rules rely on the internal format of Hive 2.2.3: the frame layout, the key encoding, `calculateKeyCrc`, the handling of `.hive` and `.hivec`, and the key order. Hive's CRC32 is not public, so the proxy carries its own implementation of the same computation. Check compatibility whenever Hive is upgraded. A scan finding a frame that matches by chance is extremely unlikely, but not impossible.

### Cookie Evaluation Criteria

Cookies are evaluated following RFC 6265.

- **Domain**: Validate the domain for which the cookie is valid
- **Path**: Validate the path for which the cookie is valid. When the `Path` attribute is empty or does not start with `/`, the default-path computed from the request path (the part before the last `/`, or `/` when there is none) is used (RFC 6265 5.2.4)
- **Expires/Max-Age**: Manage cookie expiration
  - `Expires` is parsed with the algorithm of RFC 6265 5.1.1. Besides `Wed, 21 Oct 2026 07:28:00 GMT`, it accepts `Wed, 21-Oct-2026 07:28:00 GMT`, two-digit years (`21-Oct-26`) and asctime (`Wed Oct 21 07:28:00 2026`)
  - A two-digit year from 70 to 99 is taken as 19xx and from 0 to 69 as 20xx. A value missing the day, month, year or time, a value out of range (a day outside 1 to 31, a year before 1601, or an hour, minute or second out of range) and a date that does not exist (such as 30 February) cannot be parsed, and the whole `Expires` attribute is ignored
  - `Max-Age` is taken only when it matches `^-?\d+$` (digits, optionally preceded by a single `-`) (RFC 6265 5.2.2). Values such as `0x10`, `+5` and `5s` are ignored as a whole attribute and the previously taken value is kept. A value of 0 or less expires the cookie immediately
  - `Max-Age`, when present, takes precedence over `Expires`
  - The expiry received in an upstream `Set-Cookie` is capped at 400 days after it is received (RFC 6265bis). Whether it comes from `Max-Age` or `Expires`, a later expiry is rounded down to 400 days. An expiry passed as structured data to `restoreCookies()` is not capped
  - A cookie with an `Expires` in the past or a `Max-Age` of 0 or less is not saved and deletes the saved cookie with the same name, domain and path
- **Secure**: Control cookies that are only sent over HTTPS connections
- **SameSite**: Process SameSite attribute for CSRF attack prevention

#### Acceptance Rules for Upstream Set-Cookie

A `Set-Cookie` in an upstream response (the configured origin, a relayed origin of `mirroredOrigins`, a warm-up, or a request sent from the queue) is checked against the following rules (RFC 6265 and RFC 6265bis) before it is saved to the Cookie Jar, and is not saved when it breaks one. The `Set-Cookie` in the response returned to the WebView is not affected by these rules.

| `reason` | Not saved when |
| --- | --- |
| `domainMismatch` | The request host does not domain-match the `Domain` attribute (the host neither equals the `Domain` nor ends with `.` + `Domain`) |
| `ipDomain` | The request host is an IP address and the `Domain` attribute differs from it. When they are equal, the cookie is accepted as host-only |
| `singleLabelDomain` | The `Domain` attribute contains no `.` (`com`, `.com` and so on). When it equals the request host (`localhost`, for example), the cookie is accepted as host-only |
| `mirroredOriginDomain` | A cookie from a relayed origin would also be sent to the host of the configured origin: for a host-only cookie, the relayed host equals the configured host; with a `Domain`, the configured host domain-matches that `Domain`. Cookies do not distinguish ports, so a relayed origin that differs only in the port is covered too |
| `insecureSecure` | A response other than `https` set the `Secure` attribute |
| `securePrefix` | The name starts with `__Secure-` (case-insensitive) and lacks the `Secure` attribute or an `https` response |
| `hostPrefix` | The name starts with `__Host-` (case-insensitive) and lacks any of the `Secure` attribute, an `https` response, the absence of a `Domain` attribute, or a `Path` attribute whose resolved path (the default-path for an empty value or one not starting with `/`) is `/` |
| `secureOverwrite` | A cookie from a response other than `https` would overwrite, delete or shadow an unexpired `Secure` cookie (RFC 6265bis 5.7): there is a `Secure` cookie with the same name, whose domain and the new domain domain-match in either direction (including a parent-domain `Domain` shadowing a `Secure` cookie of a child host), and whose path the new cookie's path path-matches. Host-only or not does not matter |

- The checks run in the order `Domain` (`ipDomain`, `singleLabelDomain`, then `domainMismatch`), `mirroredOriginDomain`, `insecureSecure`, `securePrefix`, `hostPrefix`, `secureOverwrite`, and the first one that applies becomes the `reason`
- This is a simplified check that does not use the Public Suffix List. A cookie whose `Domain` is a multi-label public suffix such as `co.jp` is accepted when the request host domain-matches it
- A cookie that is not saved is reported with `errorOccurred` (`operation: cookieSave`) carrying a value from the table in `reason` and the cookie name in `cookieName`. The cookie value is never included
- A `Set-Cookie` that cannot be parsed (`reason: invalidSetCookie`) and a cookie that cannot be saved because the storage is unavailable (`reason: storageFailure`) are not saved either, and are reported with `errorOccurred` (`operation: cookieSave`) carrying the exception type in `error`. In every case the request continues and the upstream response is returned to the WebView
- A response to a request sent from the queue is also not saved in some further cases, such as when the Cookie Jar was rebuilt while waiting ("Set-Cookie in Queue Responses" in [5])
- Cookies passed to `restoreCookies()` are values from the app and are not subject to these rules. `CookieRestoreEntry.fromSetCookieHeader()` also takes the attributes as they are

### Management Methods

Provides methods for cookie management. See [20] API Reference for details.

- **`getCookies()`**: Get list of currently stored cookies (values returned masked)
- **`restoreCookies()`**: Restore externally obtained cookies, including before proxy startup
- **`clearCookies()`**: Delete all cookies

## [5] Queue Resend Policy

### Queue Management

- **Stored Order**: Resend in ascending order of the stored timestamp to preserve request order
- **Unique Keys**: Derive keys from a microsecond timestamp plus a per-microsecond sequence number so that requests stored at the same moment are never overwritten
- **Persistence**: Save queue state in an encrypted Hive box (`proxy_queue_secure`). Continue resending after app restart (see "Encrypted Storage")
- **Cookies in the Stored Headers**: Of the `Cookie` header the WebView sent, only the names in `ProxyConfig.forwardWebViewCookieNames` are stored. When none remain, the `Cookie` header is not stored at all. A resend filters with the same setting at the time it is sent, so even a request stored by 0.25.0 or earlier with every WebView cookie does not send an unlisted one. The Cookie Jar at the time of the resend takes precedence ("Cookie Header" in [14]). The `Set-Cookie` of a resend response is saved to the Cookie Jar ("Set-Cookie in Queue Responses")
- **Backoff Handling**: Skip requests that are still waiting for their backoff window and send the following requests whose window has already passed, except while the queue is held after a 429 or paused for a sign-in ("Retry Strategy", "Pausing on an Authentication-Required Answer")
- **Connection Release**: A resend always reads the upstream response body to completion and releases the connection before moving on, so a queue larger than the concurrent connection limit still drains to the end
- **When Quarantine Fails**: If the request cannot be moved to the quarantine store, it stays in the queue and is retried with backoff applied (except a request that alone exceeds `quarantineMaxBytes`; see "Retention Limits")
- **Count and size limits**: A request that would exceed `queueMaxCount` (default 1000) or `queueMaxBytes` (default 50 MiB) is not stored and is answered with `503` and `{"queued":false,"error":"queue_full"}`. A request whose body exceeds `maxRequestBodyBytes` (default 10 MiB) is not queued and is answered with `413` ("Queue and Request Body Limits" under "Retention Limits")

### Retry Strategy

- **Staged Backoff**: Apply the seconds listed in `ProxyConfig.retryBackoffSeconds` in retry order (defaults to 1, 2, 5, 10, 20, 30 seconds), then keep using the last value
- **Infinite Retry**: Keep retrying for network errors, 5xx, 408 (Request Timeout) and 429 (Too Many Requests) responses, and 3xx responses other than 303
- **`Retry-After`**: When a 408 or 429 response carries `Retry-After` (seconds or an HTTP date) that points later than the usual wait, the request waits until then, but never more than one hour from now (so that an absurd value cannot stall the queue). Seconds must be digits only, and a huge number counts as one hour. A value that cannot be parsed is ignored. A `Retry-After` on a 5xx is not used
- **Holding the queue on 429**: After a 429, nothing is sent from the queue until that request is due again, because sending later requests to the same upstream would prolong the rate limit. The hold is kept in memory and cleared by `start()` and `stop()`. While it lasts, `ProxyStats.queuePausedReason` and `queuePausedReason` in the status endpoint are `rateLimited`, and `queuePausedUntil` is the time sending resumes (UTC)
- **Responses taken as delivered**: 2xx and 303 (See Other), since a 303 means that the upstream processed the request and points to the result elsewhere. A resend does not follow redirects (as with the first forward). A code listed in `authRequiredStatusCodes` is not taken as delivered

### Conditions for Giving Up a Resend

A request leaves the queue in the following case.

- **4xx Errors**: Client errors (authentication failure, invalid request, etc.). Resending cannot change the result, so the request is removed. 408 and 429 are temporary and are retried instead, and a code listed in `authRequiredStatusCodes` is not removed but pauses sending from the queue ("Pausing on an Authentication-Required Answer")
- **Owner changed**: With `queueOwnerResolver` set, the owner of the request differs from the user who signed in again. The request is removed without being sent ("Owner of Queued Requests")
- **Destination origin changed**: The scheme, host or effective port of the stored absolute URL differs from `ProxyConfig.origin` at the time of sending. This applies even to an origin listed in `mirroredOrigins` (the relay path does not accept update requests, so relayed URLs never enter the queue). The request is removed without being sent, so that a request and its cookies never go to the previous destination after the app restarts with another `origin`. The reason is `origin_changed`, the status code is `0`, and `errorMessage` is `Queue origin changed`. The check is made right before sending, once the retry wait has passed. A request stored with a relative URL by an old version is still sent with the current `origin` added, as before

Network errors, 5xx errors, 408 and 429 are treated as temporary failures: they are kept in the queue and retried.

### What Happens to a Removed Request

`ProxyConfig.dropPolicy` decides.

| Policy | Behavior | Use for |
| ------ | -------- | ------- |
| `quarantine` (default) | Move it, body included, to a quarantine store. A request that alone exceeds the total size limit (`quarantineMaxBytes`) keeps no body and is recorded in the dropped history as `quarantine_too_large` | Business data such as a sales record, where losing a request matters |
| `drop` | Discard it and keep only a history entry | Requests that can be lost safely |

- **Quarantine notification**: Emits `ProxyEventType.requestQuarantined`
- **Drop notification**: Emits `ProxyEventType.requestDropped`
- **No double bookkeeping**: A quarantined request is not also written to the dropped history. The exception is the retention limits: requests moved out of the quarantine store, and a request that alone exceeds the total size limit, are written to the dropped history (see "Retention Limits")
- **Keys kept in the history**: The dropped history also records the idempotency key and the time the request was first accepted (`acceptedAt`). This includes requests moved out of the quarantine store (`quarantine_limit`, `quarantine_expired`) and a request that alone exceeds the size limit (`quarantine_too_large`). Entries recorded before 0.19.0 have neither
- **Recording order**: Both the quarantine store and the dropped history are written before the request is removed from the queue. If the write fails the request stays queued, so it is never removed without a record. A request moved out of the quarantine store by a retention limit is likewise written to the dropped history before it is removed

### Response Body Kept with a Quarantined Request (quarantineResponseBodyMaxBytes)

The `errorMessage` of a request quarantined after a 4xx only carries the status code, such as `HTTP 400`, so the app cannot tell why the upstream refused it. When `ProxyConfig.quarantineResponseBodyMaxBytes` is above 0, the proxy keeps the start of the refusing response body as `QuarantinedRequest.responseBodyPreview`.

- **Default**: `0` (nothing is kept)
- **Accepted values**: 0 to 65536 (bytes). `start()` throws `ProxyStartException` for other values
- **Requests covered**: Only requests sent from the queue that are removed after a 4xx and quarantined. 408, 429 and `authRequiredStatusCodes` answers do not remove the request and are not covered. Requests removed by `skipPausedRequest()` or as `owner_changed` ("Owner of Queued Requests") and the dropped history (including `DropPolicy.drop`) keep no body
- **Bodies covered**: A `Content-Type` of `text/*`, `application/json` or a type ending in `+json`, in UTF-8 or US-ASCII, or without a charset
- **Compression**: A gzip body is received in full and decompressed before its start is taken, when it is at most 256 KB. A larger gzip body, and any other `Content-Encoding` (except `identity`), keeps nothing
- **Cutting**: The text is cut at the byte limit, but never inside a UTF-8 character, so it may be a few bytes shorter than the limit. Malformed bytes become U+FFFD
- **When it is `null`**:
  - The setting is disabled
  - The body has a type or encoding that is not covered
  - The body could not be read because of the request deadline (`requestTimeout`) or a decompression failure
  - The text would make a single request exceed `quarantineMaxBytes`. The request is then quarantined without it, so that text kept for investigation never costs a request that could be resent
- **Storage**: Encrypted with the rest of the quarantined request, and kept across restarts
- **Total size**: Counted toward `quarantineMaxBytes` ("Retention Limits"), so older quarantined requests are moved out sooner
- **Where it can be read**: Only through `getQuarantinedRequests()`. The admin list of quarantined requests, events, the status endpoint and the dropped history never carry it
- **Resending**: Removed when `retryQuarantinedRequest()` puts the request back in the queue. If the request is quarantined after a 4xx again, the start of that answer is kept

**Warning**: A refusing response body can contain personal data, such as the values the user entered. Enable this only when the app needs it, and show the text only to the user who sent the request.

### Pausing on an Authentication-Required Answer (authRequiredStatusCodes)

An upstream that authenticates with a cookie session lets the session expire while the device is offline. When the connection returns, the queued requests are sent with the expired session and the upstream answers 4xx, so under the rules above they are all removed before the user can sign in again.

A status code listed in `ProxyConfig.authRequiredStatusCodes` pauses sending from the queue instead of removing the request.

- **Default**: Empty. Unless codes are listed, every 4xx leaves the queue as before
- **Accepted values**: 300 to 499, so that a redirect to the sign-in page (such as `302`) can be listed. Other values are rejected at startup with `ProxyStartException` (2xx already means success and 5xx means retry)
- **`303`**: Unless listed, a `303` is taken as delivered ("Retry Strategy"). When the upstream answers an expired session with `303` (a redirect to the sign-in page), list `303`; otherwise a request that never arrived leaves the queue
- **Pause**: When a request sent from the queue is answered with a listed code, the request stays in the queue with its retry count and next send time unchanged. Sending from the queue pauses: neither the rest of the current pass nor later periodic passes send anything, because later requests are likely to fail for the same reason and their order is kept. This differs from the usual rule that later requests overtake a request waiting for its backoff ("Queue Management")
- **Notification**: Each pause raises `ProxyEventType.authenticationRequired` once. The resend result (`queueResendAttempted`) is recorded with `willRetry: true` and `dropReason: null`
- **State**: `ProxyStats.queuePausedReason` and `queuePausedReason` in the status endpoint become `authenticationRequired`. A status query by key keeps answering `queued`
- **Resuming**:
  - When `resumeQueue()` is called
  - When a request matching `ProxyConfig.authResumePaths` passes through the proxy and the upstream answers 2xx or 3xx, whatever the method. Paths relayed to `mirroredOrigins` are not matched. A 3xx counts because a sign-in form usually redirects after it succeeds. The queue resumes after the `Set-Cookie` of that response is stored in the cookie jar, so the queued requests are sent with the new session (a resend takes its cookies from the jar at the time it is sent; for the `Set-Cookie` of a resend response, see "Set-Cookie in Queue Responses"). Patterns follow "Path Pattern Notation Used by Configuration" in [1]
  - Either way sending starts without waiting for the next periodic pass. While another operation is working on the queue, the next periodic pass (every 5 seconds) sends instead
- **Pausing again**: If the same request is answered with a listed code again after resuming, the queue pauses again; it is not resent automatically. A failed sign-in answered with 2xx (an error in the body) also resumes the queue, which then pauses again for the same reason
- **Sign-in during a send**: When a resume trigger happens after a request has started to be sent, its answer is treated as one for the old session and does not pause the queue even with a listed code. The request stays in the queue and is sent with the new session at the next periodic pass. The later requests of the same pass are sent before it, as with a request waiting for its backoff
- **Moving a stuck request out**: A request that keeps getting the same answer after signing in again (a missing permission, a CSRF token of the old session and so on) can be removed with `skipPausedRequest()`. It goes to the quarantine store or the dropped history according to `dropPolicy`, with reason `authentication_required` (with `quarantine`, a request that alone exceeds `quarantineMaxBytes` is recorded in the dropped history as `quarantine_too_large`, as for a 4xx). The pause then ends and the rest are sent
- **Caution**: Listing a code that is also returned for other reasons (such as `403` for a missing permission) stops the queue on a request that signing in cannot fix, until `skipPausedRequest()` is called
- **Not persisted**: The pause is kept in memory and cleared by `stop()` and `start()`. The next start sends from the head request again and pauses again on the same answer
- **Unchanged**: The online decision, `queueExcludePaths`, and the answer to the first forward (a request whose first forward is answered with 4xx is not queued, and the answer goes to the page as-is)

### Owner of Queued Requests (queueOwnerResolver)

In a business app on a shared device, user A may leave queued requests behind and user B may then sign in. A resend takes its cookies from the cookie jar at the time it is sent ("Pausing on an Authentication-Required Answer"), so A's updates would be sent with B's session and recorded as B's data. With `ProxyConfig.queueOwnerResolver` set, the proxy records an owner with each queued request and removes, without sending, a request whose owner differs from the user who signed in.

- **Default**: `null`. Owners are neither recorded nor compared, and the proxy behaves as in 0.24.0
- **Type**: `QueueOwnerResolver` (`String? Function(QueueOwnerContext)`). It is synchronous and runs while the queue waits, so keep it short and do not throw
- **Prerequisite**: `authResumePaths` is required. When it is empty, `start()` throws `ProxyStartException`
- **When it is called**: When a request matching `authResumePaths` is answered with a 2xx or 3xx by the upstream, whatever the method. Paths relayed to `mirroredOrigins` are not matched. It is called after the `Set-Cookie` of the response is stored in the cookie jar, and before a paused queue resumes
- **What it receives**: A `QueueOwnerContext` with the sign-in request (`method`, `path`, `queryParameters`, `requestHeaders`, `requestBody`) and the response (`statusCode`, `responseHeaders`, and the decoded `responseBody`). The helpers `requestJson`, `responseJson`, `requestFormFields`, `requestBodyText`, `responseBodyText`, `requestHeader()` and `responseHeader()` help read them ([20])
- **Return value**:
  - A non-empty string becomes the current owner. When the upstream ignores surrounding spaces or letter case in the identifier, normalise it in the function
  - `null` or an empty string leaves the current owner unchanged. Return it for a failed sign-in that the upstream answers with `200` and an error in the body. A queue paused for a sign-in resumes as before

```dart
queueOwnerResolver: (context) => switch (context.requestJson) {
  {'account': final String account} => account,
  _ => null,
},
```

#### Recording and Comparing Owners

- **Recording**: The current owner at the moment the proxy received the request is recorded with it when it is queued. It stays that owner even when another user signs in while the upstream is still answering. The owner is kept when the request is quarantined and when `retryQuarantinedRequest()` puts it back
- **Comparing**: Right before a request is sent from the queue, its owner is compared with the current owner. A request waiting for its backoff is compared too, without waiting for its time. When both are known and differ, the request is not sent and leaves the queue as described in `dropPolicy` (with `quarantine`, a request that alone exceeds `quarantineMaxBytes` is recorded in the dropped history as `quarantine_too_large`)
  - The reason is `owner_changed`, the status code is `0`, and `errorMessage` is `Queue owner changed`
  - As for a 4xx, `requestQuarantined` or `requestDropped` is raised. The resend result (`queueResendAttempted`, `recentResendResults`) is recorded with `dropReason: owner_changed` and `statusCode: 0`
  - A request put back with `retryQuarantinedRequest()` while another user is signed in is quarantined again as `owner_changed`. Put it back after its owner signs in again
- **Requests not compared**: When either the owner of the request or the current owner is unknown, the request is sent as before. This covers requests queued before this setting was used, and requests queued while nobody had signed in (while there is no current owner)
- **While a sign-in is forwarded**: While a sign-in request (one matching `authResumePaths`) is being forwarded to the upstream, nothing new is sent from the queue. A resend that started before the forward is cancelled right before its body is sent and is sent again in a later pass, without counting as a failure or changing its retry count. This keeps a request from going out with the new session's cookies before the owner is known. When the forward ends, sending starts without waiting for the next periodic pass
- **Concurrent sign-ins**: Storing the `Set-Cookie` of a sign-in response, determining the owner and saving it run as one step, one sign-in at a time. Even with several sign-ins forwarded at once, the cookies and the owner are settled together in the order the responses arrive, so the session in the cookie jar and the current owner never belong to different users. When this turn cannot be acquired within 30 seconds, only the cookies are stored, the owner is left undetermined and the queue pauses with `ownerUnresolved`; the sign-in response is still returned. The same applies to `restoreCookies()`. The sign-in or restore that held the turn then checks, before settling the owner and before resuming, whether cookies were written outside the turn; if so, it does not settle the owner and pauses the queue with `ownerUnresolved`, so the queue never runs with the session and the owner belonging to different users
- **When the function returns `null`**: The current owner is kept, and a pause for authentication (`authenticationRequired`) resumes as before. A pause because the owner could not be determined (`ownerUnresolved`) does not end

#### Changing the Session Outside a Sign-in

The session in the cookie jar also changes through `restoreCookies()` and `clearCookies()`. With `queueOwnerResolver` set when the proxy was started (also after it stops), the owner is handled as follows. Without it, the behaviour is the same as in 0.25.0.

- **`restoreCookies(entries, queueOwnerId: ...)`**: As for a sign-in, nothing new is sent from the queue until the cookies are stored and the owner is settled, and a resend already started is cancelled right before its body is sent. Pass the user of the restored session as `queueOwnerId`, in the same form as `queueOwnerResolver` returns. With it, that user becomes the current owner (only the HMAC is stored) and a paused queue resumes. Without it (`null` or an empty string), and when the cookies cannot be stored, the session is taken to belong to an unknown user and the queue pauses with `ownerUnresolved` ("When the Owner Cannot Be Determined")
- **`clearCookies()`**: Removing every cookie, or a `domain` sent to the host of the configured `origin` (the host itself or a parent domain of it; a leading `.` and case are ignored), leaves the user of the session unknown, so the queue pauses with `ownerUnresolved`. It also pauses when the removal fails. Removing other domains changes nothing
- **Requests of the previous owner**: Kept in both cases. They are sent as they are once the previous owner signs in again, or when a session is restored with that user as `queueOwnerId`
- **Before the first start**: Whether a function is set is not known yet, so `queueOwnerId` is not used and the owner does not change. Apps that rely on owners should call these methods after `start()`

#### When the Owner Cannot Be Determined

When the function throws, or the owner cannot be determined or saved, and likewise for `restoreCookies()` without `queueOwnerId`, `clearCookies()` that removes the session ("Changing the Session Outside a Sign-in") and a start that cannot trust the owner record ("Storing Owners"):

- **Notification**: `ProxyEventType.errorOccurred` is raised with `phase` `queueOwnerResolve` or `queueOwnerPersist` in `data`. Because the message of an exception may quote the body, `error` carries only the type of the exception (or a short reason for a failure that is not an exception)
- **Pause**: The signed-in user is treated as a new, unknown owner, and the queue pauses with `QueuePauseReason.ownerUnresolved`. `ProxyStats.queuePausedReason` and `queuePausedReason` in the status endpoint become `ownerUnresolved`
- **Resuming**: `resumeQueue()`, or a later sign-in that is resolved to an owner. A sign-in for which the function returns `null` does not end the pause. `skipPausedRequest()` does not cover it and returns `false`
- **After resuming**: Requests of a known owner are moved out as `owner_changed`, because a different owner is taken to have signed in. Requests queued while the owner is unknown record that unknown owner, so they are moved out as `owner_changed` after the next sign-in that is resolved to an owner
- **Persistence**: The pause is kept in memory only and ends with `stop()`. The unknown owner is saved, and when a start finds that the current owner is unknown and the queue holds requests of another owner, it pauses the queue with `ownerUnresolved` again, whatever the cause (no event is raised). Requests of the previous owner are never moved out as `owner_changed` without waiting for the user. It resumes as described above

#### Storing Owners

- **HMAC**: The identifier is never stored as given. The proxy keeps only an HMAC-SHA256 of it, keyed with a key derived from the storage encryption key, and never puts it in events, the status endpoint or the admin endpoints
- **Current owner**: Saved with a fingerprint of the key in the port preference box (`proxy_port_preferences`, not encrypted), and kept across restarts. A value whose key fingerprint does not match (after the key was replaced, for example) is discarded
- **Detecting changes**: The port preference box is not encrypted, so the owner record (the owner, the key fingerprint and whether a sign-in is being forwarded) carries an HMAC-SHA256 tag keyed with a key derived from the storage encryption key. In the following cases a start raises `errorOccurred` (`phase: queueOwnerLoad`), treats the signed-in user as an unknown owner and pauses the queue with `ownerUnresolved` ("When the Owner Cannot Be Determined")
  - The tag does not match, or it is missing although a tagged record has been saved before (`reason: tagMismatch`)
  - The queue holds requests with an owner while no current owner is recorded (`reason: recordMissing`)
- **Records from 0.25.0**: A 0.25.0 record, which has no tag, is accepted once, only if no tagged record has been saved before, and is saved again with a tag. When the app goes back to 0.25.0 after starting with 0.26.0 and that version writes the record, the next start with 0.26.0 treats it as changed and pauses
- **What is not detected**: The tag detects changes to the content of the record. It cannot detect the whole port preference box being put back to an earlier state. A record whose marker and tag are both removed is also accepted as a 0.25.0 record. Hive's encrypted boxes have no way to detect tampering either ([4])
- **Owner of a request**: Stored with the request in the encrypted queue and quarantine boxes. The dropped history does not keep it
- **Sign-in in progress**: That a sign-in is being forwarded is saved as well. If the app ends after the cookies are stored and before the owner is saved, the next start treats the signed-in user as an unknown owner and, when requests of the previous owner are queued, pauses the queue with `ownerUnresolved` ("Persistence" in "When the Owner Cannot Be Determined"), because the new session cookie may already be stored
- **When the sign-in state cannot be saved**: The sign-in is still forwarded, and `errorOccurred` (`phase: queueOwnerPersist`) is raised. If the app ends during that sign-in, the next start begins with the previous owner

#### Limitations

- Requests queued with a session signed in before this setting was introduced have no owner, so they are protected only after the next sign-in
- The check depends on the identifier the function returns from the sign-in request and response. Keep the upstream's own checks as well
- The current owner and the hold during a sign-in belong to each `OfflineWebProxy` instance. Cookies are shared across instances, so with several instances running at once, the queue of another instance may send requests of the previous owner with the new session; they are not protected ("Instances and Isolates" in [17])

### Set-Cookie in Queue Responses

The `Set-Cookie` of a response to a request sent from the queue is saved to the Cookie Jar, as for a normal forward, so that later requests carry the new cookie when the upstream renews the session in its answer to a resend.

- **Scope**: Any status code (2xx, 303, a 4xx that removes the request, a response that pauses the queue for authentication, and a response that is retried). The destination is always the configured origin (`origin_changed` in "Owner of Queued Requests"), so the acceptance rules are applied as for a response of the configured origin ("Acceptance Rules for Upstream Set-Cookie" in [4]). Nothing is returned to the WebView
- **When it is not saved**: To keep a cookie of the session the resend started with from rewriting the Cookie Jar that came after it, the cookie is not saved in the following cases. Each `Set-Cookie` is reported with `errorOccurred` (`operation: cookieSave`) carrying a value from the table in `reason` and the cookie name in `cookieName`. The checks run from the top

| `reason` | When the cookie is not saved |
| --- | --- |
| `cookieJarReset` | `clearCookies()` or `restoreCookies()` was called after the resend started, or the resend started while one of them was running, with or without `queueOwnerResolver` |
| `signInInProgress` | With `queueOwnerResolver` set, a sign-in (`authResumePaths`) started forwarding after the resend started, or is still being forwarded. This includes failing to take the turn shared with saving the cookies of a sign-in and deciding the owner within the same time limit as the storage lock |
| `queueOwnerChanged` | With `queueOwnerResolver` set, the owner of the request differs from the owner at the time the response arrived |

- **Ordering**: With `queueOwnerResolver` set, the check and the save run in the same turn as saving the cookies of a sign-in response and deciding the owner ("Owner of Queued Requests"), so a cookie of the previous session never slips in between the cookies of a sign-in and its owner
- **Sign-in without a resolver**: Without `queueOwnerResolver`, the cookie is saved even when a sign-in happened while waiting, as for the response to a normal forward. Set `queueOwnerResolver` to keep a cookie of the previous session from overwriting the new one
- **Recording success**: When a request carrying an idempotency key is answered with 2xx or 303, the key is recorded before the cookies are saved, so stopping while the save waits does not make the next start send the request again. A request without a key (`enableIdempotencyKey: false`) may still be sent again on the next start, as before
- **While stopping**: When `stop()` is called after the resend started, nothing is saved, even after the proxy has started again. When stopping begins in the middle of saving, the rest is not saved. Neither is reported. The request is handled as in "Queue Management"
- Up to 0.26.0, the `Set-Cookie` of a queue response was not saved

### Update Requests That Are Never Queued (queueExcludePaths)

An update that only makes sense at the moment it is made — a register sign-in, a sign-out — causes two problems when it is queued. Sending it after the connection returns has no business meaning, and the immediate `202 Accepted` makes the web app believe it succeeded.

An update matching `ProxyConfig.queueExcludePaths` is not stored. The proxy answers with the response configured on the rule instead.

- **Default**: Empty. Without an entry every update request is queued, as before
- **Notation**: See "Path Pattern Notation Used by Configuration" in section [1]
- **Methods**: An empty `methods` list covers every update method the proxy would otherwise queue
- **Response**: Each rule carries its own `ProxyResponseConfig`, defaulting to `503` with `{"queued":false,"offline":true}`. Per-rule wording lets each screen show the right message without a front-end change
- **Marker headers**: `X-Offline-Queued: 0` and `X-Offline-Excluded: 1` are attached, so the decision can be made on a header rather than the body

The rules apply to all three paths where the proxy would otherwise queue.

| Path | Behaviour |
| ---- | ---- |
| While offline | Answer with the rule response |
| The upstream answered 5xx | **Return the upstream response as-is** and skip only the queueing |
| The upstream could not be reached | Answer with the rule response |

The 5xx response is not replaced because the upstream did answer, and the web app should see what it said.

### Reporting When the Request Was Accepted (acceptedAt)

An update stored while offline reaches the upstream only after the connection returns. A server that stamps its own clock then records the wrong business time: a connection lost at midnight and restored the next morning turns the previous day's sales into today's, and every daily total built on them is wrong.

The proxy keeps the moment it first accepted the request and sends the same value on the first forward and on every resend.

- **Header name**: `ProxyConfig.acceptedAtHeaderName` (default `X-Offline-Accepted-At`)
- **Enabled**: `ProxyConfig.enableAcceptedAtHeader` (default `true`)
- **Value**: An ISO 8601 timestamp in UTC (for example `2026-09-09T08:03:41.474467Z`), so the timezone cannot be misread
- **Scope**: Update requests only; read requests never carry it
- **Overwrite**: The value is what the proxy itself observed, so it replaces a header of the same name sent by the client
- **Stability**: Stored as `acceptedAt` on the queue entry and preserved across a quarantine retry. `queuedAt` cannot be reused because a retry updates it
- **Older data**: A queue entry saved without `acceptedAt` falls back to its `queuedAt`, converted to UTC

**Note**: The value comes from the device clock. A device whose clock is wrong while offline reports a wrong time.

### Marking Requests Sent from the Queue (replay)

The upstream cannot tell a request forwarded as soon as the screen sent it (the first forward) from a request the proxy sends later from the queue: both carry the same idempotency key and acceptance time, and the stored body is sent unchanged. The proxy marks the update requests it sends from the queue so the upstream can handle the two differently.

Take a screen that sends content which no longer matches what the upstream has on record. On the first forward, the upstream can reject it and let the user check again on the screen. From the queue, it can accept and record it instead, because rejecting it would only move it to quarantine, with no one in front of the screen to check again.

- **Header name**: `ProxyConfig.replayHeaderName` (default `X-Offline-Replay`)
- **Enabled**: `ProxyConfig.enableReplayHeader` (default `true`)
- **Value**: `1`. Use a valid, non-empty HTTP header name that differs from the idempotency key and acceptance time header names; a shared name overwrites their values on requests sent from the queue
- **Sent on**: Every update request sent from the queue, whatever put it there
  - Requests queued without a first forward because the device was offline
  - Requests queued after a 5xx or an unreachable upstream, including a first forward that reached the upstream but whose response never arrived. The idempotency key prevents a duplicate record
  - Requests put back from quarantine (`retryQuarantinedRequest`)
- **Never sent on**: The first forward and read requests
- **Overwrite**: A header of the same name sent by the client is removed from every request forwarded to the upstream, and replaced with the proxy's value on requests sent from the queue, so scripts on the page cannot claim to be a queued request
- **When disabled**: The proxy neither adds nor removes the header. A header of the same name sent by the client reaches the upstream unchanged

**Upstream responses**: To reject a first forward, answer with 4xx, such as 409 or 422. The proxy returns 4xx to the screen as it is, but queues a request answered with 5xx and sends it again with this header. A first forward rejected with 4xx also comes back from the queue with this header when the rejection never reached the proxy, for example after a timeout; the screen never saw the rejection. Give the same answer from the queue to a request already rejected under the same idempotency key.

**Note**: This is not authentication. Any request that reaches the upstream without the proxy can carry the header. Check the caller's permissions separately and use the header only to choose how to handle the request.

### Reporting the Outcome of a Resend

A resend happens in the background, so its response never reaches the page that made the request. Each attempt is reported for apps that must reconcile what the upstream actually recorded.

- **Event**: `ProxyEventType.queueResendAttempted` is raised for every outcome — success, quarantine, drop and retry
- **Content**: URL, method, status code, success, idempotency key, drop reason, whether it will retry, and the attempt time
- **Body**: Never included, so business data does not leak into a monitoring path
- **Unreachable upstream**: The status code is `0`. It is also `0` for a request not sent because it belongs to another owner (`owner_changed`) or because its destination origin changed (`origin_changed`)
- **Overlapping with `stop()`**: When the answer to a resend arrives while `stop()` is closing the storage, the result (`queueDrained`, `queueResendAttempted`, `recentResendResults`) is not recorded and the request is not removed from the queue. If the request succeeded and its idempotency key could be recorded, the next start treats it as delivered and removes it without sending it to the upstream again. Otherwise it is sent again with the same key
- **Existing event**: `ProxyEventType.queueDrained` now also carries `statusCode` and `idempotencyKey`
- **Recent outcomes**: `recentResendResults` exposes up to 20 entries. They are held in memory for monitoring and are not persisted
- **Query in the URL**: The Dart API `recentResendResults` keeps the full URL including the query. The `url` of the event follows `ProxyConfig.includeQueryInEvents` and drops the query and fragment by default ("URLs in Events" in [18]). The `recentResendResults` of the status endpoint always drops the query and fragment, whatever the setting

### History Management

Provides methods for queue management. See [20] API Reference for details.

- **`getQuarantinedRequests()`**: List quarantined requests. Bodies are not returned (the start of the response body kept by `quarantineResponseBodyMaxBytes` is). Ordered by quarantine time, oldest first
- **`retryQuarantinedRequest(id)`**: Put the request back in the queue after the cause is fixed. The retry count is reset and the stored timestamp is set to the moment it was accepted, so it is sent after requests already waiting. `acceptedAt`, which carries the business time, is left untouched. The owner (`queueOwnerResolver`) is kept, and the kept start of the response body is removed. An item waiting for migration cannot be resent
- **`discardQuarantinedRequest(id)`**: Discard a request after reviewing it. An item waiting for migration cannot be discarded
- **`clearQuarantinedRequests()`**: Discard every quarantined request
- **`getDroppedRequests()`**: Get history of dropped requests. Useful for debugging and troubleshooting. Ordered by drop time, oldest first
- **`acknowledgeDroppedRequests()`**: Mark the history as seen. The entries themselves are kept

### Noticing Unhandled Requests

- **`ProxyStats.quarantinedCount`**: Number of quarantined requests. Anything above zero needs a decision
- **`ProxyStats.unacknowledgedDroppedCount`**: Number of dropped history entries not acknowledged yet. Check it at startup to notice requests discarded while nobody was watching
- **Entries waiting for migration**: Both counts include entries still waiting in a legacy plain box

### Encrypted Storage

- **Scope**: The queue (`proxy_queue_secure`), the quarantine store (`proxy_quarantined_requests_secure`) and the dropped history (`proxy_dropped_requests_secure`) are AES-256 encrypted Hive boxes. The dropped history is included because moving requests out of the quarantine store copies their URLs, query included, into it
- **Key**: Shared with cookies. Verification and the decision tables follow "Encryption Key Management and Verification" in section [4]
- **What is encrypted**: Only the values. The box keys (IDs derived from the time an entry was stored) stay in the clear
- **What is kept**: The queue and the quarantine store keep the URL (query included), the method, the headers the client sent and the body. The dropped history keeps no headers or body

### Migration from Legacy Plain Boxes

The plain boxes of 0.14.0 or earlier (`proxy_queue`, `proxy_quarantined_requests`, `proxy_dropped_requests`) are migrated to the encrypted boxes automatically.

- **Procedure**: Open the legacy box in the clear → copy the entries to the encrypted box keeping their keys → `flush()` the encrypted box → `clear()` the legacy box → close it → delete its file
- **IDs**: Keys are kept, so `X-Offline-Queue-Id` and quarantine IDs do not change
- **Failed deletion**: If the file cannot be deleted after `clear()`, the box is already empty, so processing continues and `errorOccurred` is raised with `operation: legacyStorageDelete`
  - When a legacy box is deleted inside `start()` (the migration when the key already exists, and the deletion of a legacy box left empty), an app that subscribes after `start()` does not receive the event
  - A legacy box left empty is deleted again by the next `start()`
- **Interruption**: Resending does not run during a migration, so if the process dies between copying and `clear()`, copying again with the same keys next time gives the same result
- **Caveats**: Whether `flush()` guarantees that the data reaches the disk (as fsync does) is not verified, so a power loss may still lose both copies. Deleting the old file does not guarantee erasure from flash storage
- **Rolling back**: Rolling back to 0.14.0 or earlier hides the migrated data. While rolled back, the migrated unsent queue is not sent. Upgrading again migrates the requests stored while rolled back as well
- **Retention limits**: The retention limits also apply to the migrated quarantine store and dropped history (within the same `start()` when migrated in stage 2, after the migration when it is deferred). With the defaults, quarantined requests beyond the limits move to the dropped history without their body and headers, and dropped history entries older than 30 days are removed even when unacknowledged. Acknowledged dropped history entries beyond the count limit are removed as well, oldest first. To keep them, set the corresponding settings to `0` (`Duration.zero` for the periods)

#### When the Migration Runs

- **Normally**: In stage 2 (section [4]), before resending starts. An ordinary update from 0.14.0 already has the key, so it takes this path
  - On failure (including a lock that cannot be acquired within 30 seconds), any copied entries are removed from the encrypted box, the boxes opened in stage 2 are closed, and `start()` fails with `ProxyStartException`. The legacy box remains, so the next `start()` migrates it again
- **Deferred migration**: When this proxy instance generated the encryption key itself (including in a cookie API called before `start()`; the decision is per instance, not per process), the migration is not run in stage 2 on any platform; it waits until 30 seconds after the key was generated
  - Android secure storage updates the in-memory value first and writes to disk asynchronously. Reading the key back in the same process does not prove it was written
  - With no way to confirm that the write was committed, the proxy waits instead (the wait does not guarantee the commit; not verified on devices)
  - Whether the iOS / macOS Keychain and other platforms commit the write immediately has not been verified on devices, so every platform takes the safe side
- **Running the deferred migration**
  - It runs only while the proxy is running. When `start()` is called again on the same instance and a legacy box is still there, the migration is scheduled again
  - It runs inside the same exclusion as queue draining: it waits for a drain in progress, and no drain starts until the legacy box has been cleared. The quarantine lock (for the quarantine store) or the history lock (for the dropped history) is held until `clear()`
  - If it fails before `clear()`, the copied keys are removed from the encrypted box before the exclusion is released, and the next 5-second periodic task tries again. The periodic task waits for the deferred migration to finish before draining the queue, so queue draining keeps running even if the migration keeps failing. The failure is reported with `errorOccurred` (`operation: legacyStorageMigration`), except when a lock could not be acquired
  - In case the copied keys cannot be removed, the keys of the legacy box are kept in memory. Until the legacy box is empty, entries with the same keys in the encrypted box are left out of resending, quarantine changes, dropped-history removal, counts and lists
  - After migrating, the retention limits are checked right away

#### While the Migration Waits

- **Resending**: Resending from the encrypted queue does not stop (online updates bypass the queue and go straight upstream, so stopping could not preserve order anyway). Items in the legacy queue are not sent until migrated, so they go after the others. Once migrated, they are sent in stored-time order
- **Counts**: `queueLength`, `quarantinedCount`, `droppedRequestsCount` and `unacknowledgedDroppedCount` of `getStats()`, and `queueLength`, `quarantinedCount` and `unacknowledgedDroppedCount` of the status endpoint, include the legacy boxes, so a web app that blocks settlement while something is unsent does not miss the legacy queue
- **Lists**: `getQueuedRequests()`, `getQuarantinedRequests()` and `getDroppedRequests()` include the legacy boxes with `pendingMigration` set to `true`. Entries from both boxes are merged in stored order, the `limit` of `getQuarantinedRequests()` and `getDroppedRequests()` counts from the head after merging, and header masking applies the same way
- **Quarantine operations**: A quarantined request in the legacy box can be neither resent nor discarded. `retryQuarantinedRequest()` and `discardQuarantinedRequest()` return `false`, and the administrative endpoints answer `409`
- **Acknowledgement**: `acknowledgeDroppedRequests()` also acknowledges the legacy history, so those entries do not turn unacknowledged again after migration
- **Clearing**: `clearQuarantinedRequests()` clears the legacy box inside the quarantine lock, and `clearDroppedRequests()` inside the history lock. Sharing the lock with the migration keeps cleared entries from being copied into the encrypted box
- **Retention limits**: Entries in a legacy box are not subject to the retention limits until they are migrated

#### Relation to `stop()`

- `stop()` first raises a stopping flag. Queue draining checks it before moving on to the next item and exits
- A deferred migration that has not started copying is cancelled without waiting. One that has started copying is awaited
- If a queued item whose send has finished is being saved (recorded in the quarantine store or the dropped history and removed from the queue), the boxes are closed only after that finishes. Closing midway would leave the item both recorded and still queued, duplicating it at the next startup
- An item that tries to start saving after the boxes began closing is not saved; it stays queued and is resent at the next startup. A request still being sent is not awaited

#### Cookies

- The legacy plain cookie box (`proxy_cookies`) is migrated immediately in stage 1, as before, because lost cookies only cost a sign-in
- A cookie whose key already exists in the encrypted box is not copied, so a newer session is never overwritten by an old value

### Retention Limits

The following `ProxyConfig` settings limit what the queue, request bodies, the quarantine store and the dropped history keep.

| Setting | Default | Counted on | When exceeded |
| --- | --- | --- | --- |
| `quarantineMaxCount` | 1000 | Number of quarantined requests | Move the oldest to the dropped history (`quarantine_limit`) |
| `quarantineRetention` | 30 days | Time since `quarantinedAt` | Move to the dropped history (`quarantine_expired`) |
| `quarantineMaxBytes` | 20 MB | Estimated total of bodies, header names and values, and the kept start of response bodies | Move the oldest to the dropped history (`quarantine_limit`) |
| `droppedRequestMaxCount` | 1000 | Number of dropped history entries | Remove the oldest acknowledged entries. Unacknowledged entries are never removed by count |
| `droppedRequestRetention` | 30 days | Time since `droppedAt` | Remove, acknowledged or not |

- **Zero and negative values**: `0` (`Duration.zero`) disables that limit. A negative value makes `start()` throw `ProxyStartException` (except the queue and request body limits; see "Queue and Request Body Limits" below)
- **Order of moving out**: A request is written to the dropped history before it is removed from the quarantine store, and is not removed if the write fails. `statusCode` and `errorMessage` keep the values from the quarantine, and `requestDropped` carries `quarantineId` in its `data`
- **A single request over the total size limit**: It neither pushes existing requests out nor enters the quarantine store. Its body is dropped, it is recorded in the dropped history as `quarantine_too_large`, and it is then removed from the queue. "A request that cannot be quarantined stays queued" does not apply, so the same 4xx is not retried forever
- **A newly quarantined request**: The check that runs when a request is quarantined never moves out that request
- **When the limits are checked**: At startup (inside `start()`, after storage initialization), whenever a request is quarantined or a history entry is added, in the hourly periodic task, and after a deferred migration
- **Locks**: Changes to the quarantine store run under the quarantine lock and changes to the dropped history under the history lock. When several are needed they are taken in the order queue-drain exclusion → quarantine lock → history lock. When a lock cannot be acquired within 30 seconds, the startup and periodic checks and the deferred migration wait for the next periodic task, while mutating APIs (resend, discard, clear, acknowledge) throw `QueueOperationException`
- **Compaction**: Hive deletes logically, leaving deletion frames in the file. The checks at startup, every hour and after a deferred migration compact the boxes (`compact()`) outside the locks. Neither guarantees erasure from flash storage
- **Memory**: Hive loads every value of an open box into memory, so the quarantine store is bounded by total size as well as count. Opening it may briefly use about twice the size limit
- **Events**: Events raised by the check at startup do not reach an app that subscribes after `start()`. `ProxyStats.unacknowledgedDroppedCount` still reveals them

#### Queue and Request Body Limits

Up to 0.25.0 the queue had no limit and request bodies were read whatever their size. A broken page or a malicious web page that keeps sending large requests could use up the memory and storage of the device, so 0.26.0 adds the following limits.

| Setting | Default | Range | Counted on | When exceeded |
| --- | --- | --- | --- | --- |
| `maxRequestBodyBytes` | 10 MiB | 1024 to 268435456 (256 MiB) | The body of one request | Neither forwarded nor queued; answered with `413` |
| `queueMaxCount` | 1000 | 1 to 100000 | Number of queued requests | Not stored; answered with `503` and `{"queued":false,"error":"queue_full"}` |
| `queueMaxBytes` | 50 MiB | 1048576 (1 MiB) to 1073741824 (1 GiB) | Total size of the queue | Not stored; answered with `503` and `{"queued":false,"error":"queue_full"}` |

- **Values out of range**: `start()` throws `ProxyStartException`. `0` cannot disable these limits
- **Checking the body**: `Content-Length` is checked first, and a body over the limit is never kept. For a request without `Content-Length` (chunked), the proxy counts while reading and drops what it has read as soon as the limit is exceeded
- **The `413` answer**: `413 Payload Too Large` with `Content-Type: application/json; charset=utf-8`, `Cache-Control: no-store`, `X-Offline-Queued: 0`, `Connection: close` and the body `{"queued":false,"error":"request_body_too_large"}`. It is the same online and offline, and the request is never queued (sending it later would be just as large). An offline request matching `queueExcludePaths` gets the exclusion answer without its body being read
- **The connection**: Closing a connection with unread data sends a reset to the client, which then cannot read the `413`. The proxy therefore reads and discards the rest of the body, without keeping it, before answering, and closes the connection (later requests are not taken on the same keep-alive connection). At most 16 MiB is discarded: when `Content-Length` exceeds the limit by more than 16 MiB the proxy answers without reading, and a chunked body is no longer read after 16 MiB has been discarded. In that case the client may see the connection closed while sending and never read the `413`
- **Web storage**: The bridge of `enableWebStorageInheritance` (`POST /__offline_web_proxy/web_storage`) uses the smaller of `maxRequestBodyBytes` and 5 MiB, and answers with the same `413` beyond it (see "Web Storage Bridge" in [5])
- **Size of a queued request**: The UTF-8 length of the URL and of the header names and values, plus the length of the body. Bookkeeping fields such as the next retry time and the overhead of the stored format are not counted, so the limit only roughly bounds memory and storage use and is not exact (requests moved back from quarantine are not refused either)
- **Checking the queue**: Before a request is stored, the current count and total plus this request are checked. The count is checked first and gives `limit: count`; exceeding the total size (including a single request larger than `queueMaxBytes`) gives `limit: bytes`. The request is not stored, the answer is `503` with `{"queued":false,"error":"queue_full"}` and `X-Offline-Queued: 0` (the body tells it apart from `{"queued":false}` for a queue that cannot be written), and `errorOccurred` (`phase: queueLimit`, `limit`) is emitted. `requestQueued` is not emitted. An update request answered with an upstream 5xx still gets the upstream answer as is, without `X-Offline-Queued` ("Update requests answered with an upstream 5xx" in [10])
- **Same idempotency key**: A request the page sends again with the same idempotency key gets the existing queue ID whatever the limits, since it does not grow the queue
- **Requests already queued**: They are never removed because of these limits. When the queue is over a limit at startup (for example after lowering it) nothing is removed either; new requests are refused until sending or quarantining brings the queue under the limit
- **Requests moved back from quarantine**: `retryQuarantinedRequest()` and the admin API resend are not refused by these limits. The user moves back a request after checking it, and the request is already on the device
- **How the queue is counted**: Every request in the box is counted when the box is opened (and at the first check after the box or the legacy box waiting for migration changes), keeping the size of each request. After that, every check matches the kept sizes against the keys of the box: keys missing from the record are counted from the box, and keys no longer in the box are dropped from the record. The total therefore stays right whichever way a request leaves the queue (successful resend, quarantine, drop, owner change, `skipPausedRequest()`, stop and start, storage recovery). Requests in the legacy plaintext queue (`proxy_queue`) still waiting for migration are counted too
- **Concurrent requests**: The check and the write run one request at a time, so requests that arrive together cannot exceed the limits. When this lock cannot be acquired within 30 seconds, the request is not stored and is answered with `503` and `{"queued":false}`, as for unusable storage

### Order of Lists and Limit-Based Removal

- The lists (`getQueuedRequests()`, `getQuarantinedRequests()`, `getDroppedRequests()`), the `limit` of `getQuarantinedRequests()` and `getDroppedRequests()`, the resend order of the queue, and "oldest first" removal by the retention limits all follow the stored time (`queuedAt` / `quarantinedAt` / `droppedAt`)
- Equal times are ordered by the key read as a time in a common unit (19 digits plus a sequence number as microseconds and sequence, 16 digits as microseconds, 13 digits as milliseconds), and then by the key string
- An entry whose stored time cannot be read counts as the oldest
- Among entries with the same stored time, an entry whose key cannot be read as a time goes after those whose keys can
- Hive orders keys lexicographically, and the 19-digit keys used since v0.11.0 sort before the older 13-digit and 16-digit keys, so key order is not stored order
- Stored times are local times without a UTC offset, so a time zone change or the end of daylight saving time can shift the order and the retention decisions

### Status Endpoint

The unsent count and the online state were reachable only from the Dart API, so showing them on the screen meant writing a bridge in the app. `ProxyConfig.statusPath` (default `/__offline_web_proxy/status`) returns the same information as JSON.

- **Method**: `GET` only (the `HEAD` the router adds to a `GET` route is handled the same way). Never forwarded upstream and excluded from statistics and events. A `GET` is also omitted from the request log
- **Disabling**: An empty value leaves the route unregistered, and the fallback and 504 pages no longer receive the auto-reload script (see Auto-reload of the Fallback Page in [10])
- **Validation**: Same rules as `healthCheckPath`; a value equal to `healthCheckPath` is rejected at startup
- **Response header**: `Cache-Control: no-store`
- **Counts**: `queueLength`, `quarantinedCount` and `unacknowledgedDroppedCount` are the values of `getStats()` and include entries still waiting for migration from a legacy plain box

```json
{
  "isOnline": true,
  "onlineDecisionSource": "connectivity",
  "isUpstreamReachable": true,
  "upstreamCircuitState": "closed",
  "queueLength": 0,
  "quarantinedCount": 0,
  "unacknowledgedDroppedCount": 0,
  "queuePausedReason": null,
  "queuePausedUntil": null,
  "recentResendResults": []
}
```

- **`queuePausedReason`**: Why sending from the queue is stopped (the name of `queuePausedReason` in `getStats()`): `null` when it is not, `"authenticationRequired"` while it waits for a sign-in ("Pausing on an Authentication-Required Answer"), `"rateLimited"` while it is held after a 429 ("Retry Strategy"), `"ownerUnresolved"` while it is stopped because the owner could not be determined ("Owner of Queued Requests"). When both the sign-in wait and the 429 hold apply, `"authenticationRequired"` is returned, because it needs the user to act. `"ownerUnresolved"` is likewise returned in preference to the 429 hold (the sign-in wait and `"ownerUnresolved"` never occur together)
- **`queuePausedUntil`**: When sending resumes on its own (UTC ISO 8601). Set only for `"rateLimited"`, `null` otherwise
- **`recentResendResults`**: The latest resend outcomes ("Reporting the Outcome of a Resend"). Because the page can read them, the query (from `?`) and fragment (from `#`) are removed from `url` whatever `includeQueryInEvents` says. Use the Dart API `recentResendResults` when the full URL is needed

With it, "block settlement while something is unsent", "show the unsent count" and "hide the sign-in when offline" are decided entirely in the web app.

#### Looking Up a Request's State

A page that sends an update request with its own idempotency key (section [6]) can look up where that request stands by the key. Typical uses are to keep showing a request as unsent after the page is reopened, or to notice a quarantined or dropped request and ask for it to be taken again.

- **Request**: `GET {statusPath}?idempotencyKey=<key>`. Repeat the parameter for several keys
- **Input**: Keys are matched with surrounding whitespace removed, and empty keys are ignored. Up to 50 keys of up to 200 characters each; beyond that the answer is `400` with `{"error": "…"}`. A query that cannot be decoded (invalid UTF-8, for example) is answered with `400` by shelf, with or without a key, as before. A key given twice is answered twice, in the order given
- **Response**: The usual fields plus `requests`, in the order the keys were given (empty keys left out)
- **Without a key**: The response is unchanged (no `requests`)
- **Read-only**: The lookup never changes the queue or the quarantine store
- **API**: `getRequestStatuses()` makes the same decision (section [20])

```json
{
  "isOnline": true,
  "queueLength": 1,
  "requests": [
    {"idempotencyKey": "3f0c…", "state": "queued", "acceptedAt": "2026-09-27T01:23:45.678Z"},
    {"idempotencyKey": "9a41…", "state": "quarantined", "acceptedAt": "2026-09-26T23:00:00.000Z", "statusCode": 409},
    {"idempotencyKey": "c7d2…", "state": "unknown"}
  ]
}
```

(Some fields other than `requests` are omitted.)

| `state` | Meaning | `statusCode` |
| --- | --- | --- |
| `queued` | Waiting in the queue, including a request waiting to be resent after 5xx or an unreachable upstream, and while the queue is paused for a sign-in | None |
| `quarantined` | Rejected by the upstream with 4xx and kept in quarantine | Value the upstream returned |
| `delivered` | Sent from the queue and answered with 2xx or 303 by the upstream, for `idempotencyRetention` (24 hours by default) | None |
| `dropped` | In the dropped history | Value the upstream returned (`0` when none) |
| `unknown` | Found nowhere | None |

- **`acceptedAt`**: When the request was first accepted (ISO 8601 in UTC). Returned for `queued`, `quarantined` and `dropped` when known; never for `delivered` or `unknown`
- **Where it looks**: The queue, the quarantine store, the dropped history and the delivered keys recorded in `proxy_idempotency`, including entries still waiting for migration from a legacy plain box
- **A key in several places**: The first match in the order `delivered` → `queued` → `quarantined` → `dropped` wins. Once the upstream has accepted the request, the page has nothing left to do. The same key can sit in several places:
  - Queue deduplication looks only at the queue, so a request with the key of a quarantined request is queued as well
  - `retryQuarantinedRequest()` puts a request back without checking whether the queue already holds the same key
- **When the answer is `unknown`**:
  - A request the upstream answered on its first forward with anything but 5xx (2xx, 3xx or 4xx), and a request kept out of the queue by `queueExcludePaths`, are not recorded and are `unknown`; the page receives that answer directly. A 5xx or an unreachable upstream on the first forward puts the request in the queue, so it is `queued`
  - A request that was found before becomes `unknown` once its record is gone:
    - when a quarantined request is discarded (`discardQuarantinedRequest()`, `clearQuarantinedRequests()` or the administrative endpoint)
    - when a dropped record expires or is removed by the count limit, and on `clearDroppedRequests()`
    - when a delivered record passes `idempotencyRetention`
  - Dropped records made before 0.19.0 carry no key and are never found
  - Every key is `unknown` while `enableIdempotencyKey` is `false`
- **Transitions**:

| State | Next state |
| --- | --- |
| `queued` | `delivered` (2xx or 303, or treated as sent because the delivered records already hold the key), `quarantined` (4xx other than 408 and 429, `owner_changed` or `origin_changed`), `dropped` (4xx, `owner_changed` or `origin_changed` with `dropPolicy` `drop`, or `quarantine_too_large`). Stays `queued` on 5xx, 408, 429, a 3xx other than 303 or an unreachable upstream, and while the queue is paused by an `authRequiredStatusCodes` answer. The request that paused the queue becomes `quarantined` or `dropped` through `skipPausedRequest()` |
| `quarantined` | `queued` (`retryQuarantinedRequest()`), `dropped` (`quarantine_limit`, `quarantine_expired`), `unknown` (discarded) |
| `dropped` | `unknown` (expired or removed by the count limit, `clearDroppedRequests()`) |
| `delivered` | `unknown` (after `idempotencyRetention`) |

- **Consistent reads**: A request moving between stores is written to its new store before it is removed from the old one, and the lookup reads every store in one go without yielding. A request in the middle of a move is therefore never reported as `unknown`
- **When the stores cannot be read**: If the queue, the quarantine store, the dropped history or `proxy_idempotency` is not open — during startup, shutdown or a storage recovery, for example — the answer is `503` with `{"error": "…"}` rather than `unknown`, because `unknown` would make the page forget a request it is still waiting for. A response without a key still reports the counts as 0, as before
- **Access**: Same as the status endpoint (section [5], Origin Control for Internal Endpoints, and section [2], Restricting Access). Requests without an `Origin` are allowed, so another app on the device that knows a key can look it up. **Use keys that cannot be guessed, such as version 4 UUIDs.** The answer carries no body, headers or URL, and covers only the keys asked for
- **Keys longer than 200 characters**: A request sent with a key of 201 characters or more cannot be looked up over HTTP

### Administrative Endpoints

Setting `ProxyConfig.enableAdminApi` to `true` exposes the quarantine store over HTTP. The person who resolves the cause is usually standing at the screen, so the controls belong on the page. Disabled by default.

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/__offline_web_proxy/admin/quarantine` | List quarantined requests (never the body) |
| `POST` | `/__offline_web_proxy/admin/quarantine/<id>/retry` | Put one back on the queue |
| `DELETE` | `/__offline_web_proxy/admin/quarantine/<id>` | Discard one |

- **List items**: `id`, `url`, `method`, `quarantinedAt`, `queuedAt`, `acceptedAt` (all ISO 8601 in UTC), `reason`, `statusCode`, `errorMessage`, `pendingMigration` and `idempotencyKey` (`null` when there is none), ordered by quarantine time, oldest first. The kept start of the response body (`responseBodyPreview`) is left out, because it may contain personal data
- **Responses**: `200` with `{"retried": true}` for a resend and `{"discarded": true}` for a discard
- **Failure responses**: `404` when no item matches, and `409` when the item is still waiting for migration from a legacy plain box. Both set `retried` or `discarded` to `false` and carry the reason in `error`. `500` (`text/plain`) when the quarantine lock cannot be acquired within 30 seconds

### Web Storage Bridge

With `enableWebStorageInheritance`, HTML responses get the bridge URL (`/__offline_web_proxy/web_storage/snapshot`) injected, and the page saves a snapshot of its web storage with `POST` and reads it back with `GET`.

- **Storage**: The encrypted box `proxy_web_storage_secure` ("Data Stored on the Device" in [1]). The plain box `proxy_web_storage` of 0.25.0 and earlier is moved and then deleted at startup when the bridge is on, and deleted without being opened when it is off
- **Accepted requests**: Only requests from pages of the proxy's own origin. The origin is compared with the proxy itself, not with the configured upstream origin: the scheme is `http`, the port is the one the request came in on, and the host name is one the `Host` check ([2]) accepts (`ProxyConfig.host`, `127.0.0.1`, `localhost`, `[::1]`). A value with a path and the like, and `null`, never match
  - `POST` requires `Origin`; without it the answer is `403`
  - `GET` without `Origin` is accepted (a same-origin `GET` `fetch` does not send one). When present it must match
  - A request whose `Sec-Fetch-Site` is present and is neither `same-origin` nor `none` (`same-site`, `cross-site`) gets `403`, whatever the method
  - Methods other than `GET` and `POST` get `405` (`Allow: GET, POST`)
- **Responses**: Every response (`200`, `403`, `404`, `405`, `413`, `500`) carries `Cache-Control: no-store`
- **Internal endpoint**: Never forwarded upstream, never given CORS headers (whatever `corsAllowedOrigins` says), and not counted in the statistics or events. The secret check (`requireAccessToken`) and the `Host` check apply as to any other request
- **When disabled**: `/__offline_web_proxy/web_storage` and the paths below it are answered with `404` (`Cache-Control: no-store`) for every method and never forwarded upstream
- **Body limit**: The smaller of `maxRequestBodyBytes` and 5 MiB ("Queue and Request Body Limits"). A body that cannot be read is not stored, and `200` is returned
- **Access token**: With `requireAccessToken: false`, another app on the device can read the snapshot with a `GET` without `Origin`. Keep `requireAccessToken` enabled when `enableWebStorageInheritance` is on
- **Damaged encrypted box**: When the encrypted box cannot be opened or holds a value it never stores, it is rebuilt (the page can recreate the snapshot), `errorOccurred` (`phase: webStorageRecovery`) is raised, and startup continues. A plain box left over is still moved into the rebuilt box
- **Migration failure**: If moving the plain box fails (including after the encrypted box was rebuilt), or deleting it with the bridge off fails, startup continues and `errorOccurred` (`phase: webStorageMigration`, `error` is the exception type) is raised. The plain box is closed and kept, and moved again at the next start
- **Deletion**: `clearWebStorageSnapshot()` ([20]). While the box is open it is emptied and compacted; otherwise the files of both boxes are deleted. It can be called whether or not the proxy is running, whatever the setting. Erasure from flash storage is not guaranteed

### Origin Control for Internal Endpoints

The status and administrative endpoints serve only callers on the proxy's own origin.

- A request without an `Origin` header is allowed, because a same-origin `fetch` does not send one
- A request whose `Origin` equals the proxy's own (`http://<host>:<port>`) is allowed. `127.0.0.1` and `localhost` name the same proxy, so either spelling is accepted
- Anything else is answered with `403`
- They are excluded from the CORS middleware and never carry `Access-Control-Allow-Origin`, whatever `corsAllowedOrigins` says
- A request without an `Origin` is allowed, so if the secret check (`requireAccessToken`, on by default) is disabled, other apps on the device can reach them too (section [2], Restricting Access)

**Note**: Same-origin also means *every script running on the page*. Enabling the administrative endpoints while the page still loads third-party scripts from a CDN would let such a script reach as far as discarding a quarantined request. Move those files into the bundled assets (section [3]) first.

## [6] Idempotency

### Duplicate Request Prevention

A queued request is resent without knowing whether the upstream already received it. If the upstream finished processing and only the response was lost, the resend can apply the same update twice. To avoid that, each update request is assigned one key that is sent on the first forward and on every resend.

- **When the key is decided**: On receiving the request. A key supplied by the client is kept; otherwise the proxy generates one
- **How keys are generated**: From random data, not from the body. Two identical sales totals in a row must not be treated as the same request and collapsed into one
- **Where it applies**: Both the forwarded attempt and every queue resend carry the same key
- **Queue deduplication**: Resubmitting the same key does not add a second queue entry; the ID of the queued request is returned instead, even when the queue limits ("Queue and Request Body Limits" in [5]) are exceeded
- **Key conflicts**: When a request with the key the client attached is already queued but its owner ("Owner of Queued Requests" in [5]) or its content differs, nothing is stored and the answer is `422` with `{"queued":false,"error":"idempotency_key_conflict"}` and `X-Offline-Queued: 0`. Returning the ID of another request would let the page look up or act on that request. The content is compared through the SHA-256 of the method, URL and body (`requestFingerprint`) recorded when the request is stored; a request stored by 0.25.0 or earlier without it is compared by method and URL. The owners count as equal when `queueOwnerResolver` is not set and when both are unknown. An update request answered with an upstream 5xx still gets the upstream answer as is, without `X-Offline-Queued`
- **Skipping delivered requests**: A key already known to have reached the upstream within the retention period is not resent
- **Looking up the state**: A page can look up a request by the key it attached (section [5], "Looking Up a Request's State" under Status Endpoint)

### Division of Responsibility

The proxy guarantees only that the same operation carries the same key. **Deduplication itself must be implemented on the upstream server.** The proxy cannot tell a lost response from a request that never arrived.

### Supported Headers

- **`ProxyConfig.idempotencyHeaderName`**: Defaults to `Idempotency-Key`; change it to match the upstream
- **`ProxyConfig.enableIdempotencyKey`**: Set to `false` to send no key

### Retention Period

- **24 hours by default**: Configurable via `ProxyConfig.idempotencyRetention`. After it expires, a request carrying the key is treated as new
- **Storage**: Persist with Hive. Valid even after app restart
- **Expiry**: Removed by the hourly maintenance task
- **Recorded key**: From 0.26.0 the box key is `h1:` followed by the HMAC-SHA256 of the idempotency key in hex (67 bytes). The HMAC key is derived from the storage encryption key with a purpose label (`offline_web_proxy.idempotency_key`), the same mechanism as the owner HMAC with a different label. This keeps the key the page sent out of the unencrypted box. The length of the key makes no difference
- **Records of 0.25.0 and earlier**: They are also looked up with the value the 0.25.0 rule produces (a key of 255 bytes or less in UTF-8 as is, including a short key starting with `sha256:`; a longer key as `sha256:` followed by its SHA-256). New records never use it. Old records are removed once past the retention period, so they disappear on their own. Under the 0.25.0 rule a short `sha256:<64 hex digits>` key and the longer key it hashes point at the same record, so such old records cannot be told apart (new records can)
- **When the key is replaced**: Records in the new format can no longer be looked up and stay until they expire. Until then a request with the same key is not held back as already delivered
- **Compaction**: The box is compacted after expired keys are removed (erasure from flash storage is not guaranteed)
- **Broken records**: When the box cannot be opened, or holds a value that cannot be read as a recorded time, it is rebuilt, startup continues, and `ProxyEventType.errorOccurred` (`phase: idempotencyStoreRecovery`) reports it. This covers records written by 0.21.0 and earlier with a key over 255 bytes ("Discarding the Cookie Box" in [4]). Rebuilding loses the keys recorded within the retention period, so during that period a request with the same key is not held back as already delivered, and the request-state lookup returns `unknown` instead of `delivered`. This is chosen because it does less harm than a proxy that cannot start

## [7] Response Compression

### Coordination with Upstream Server

The upstream link stays compressed to save bandwidth, and the WebView receives the body decompressed. The WebView link is loopback, so compressing it gains nothing.

- **Setting**: `ProxyConfig.enableUpstreamCompression` (default `true`)
- **Value sent**: Every request the proxy sends upstream carries `Accept-Encoding: gzip`. The `Accept-Encoding` sent by the WebView is not passed on
  - This covers forwarding, requests sent from the queue, warmup and relays to `mirroredOrigins`. All of them send the same value so that the stored response cannot differ between routes (section [8], "Why `Vary: Accept-Encoding` is not a skip condition")
  - Only gzip is requested. HTTP deflate mixes the zlib format and raw deflate, which is not worth telling apart, and dart:io cannot decompress brotli (`br`)
  - The exception is a request carrying `Range`, which is sent `identity`: a range of a compressed representation points into the compressed bytes and cannot be decompressed. Range responses are never stored, so keeping the value the same on every route still holds
- **Decompression**: A response whose `Content-Encoding` names gzip alone is decompressed once the body has been read, and `Content-Encoding` is removed. `Content-Length` follows the decompressed body
  - Caching, HTML and CSS rewriting (section [1], "HTML and CSS Rewriting"), warmup reference extraction and the response to the WebView all use the decompressed body
  - A response without a body (`HEAD`, `204`, `304`, or an empty body) only loses its `Content-Encoding`, so it looks the same as a `GET` for the same URL
  - A `206` response, or one carrying `Content-Range`, is not decompressed
  - Decompression runs synchronously on the isolate that received the body
- **When decompression fails**: The status, headers and body are returned unchanged and the response is not cached. The status is not turned into `502` or similar, so that an update the upstream has already processed is not mistaken for a 5xx and queued. The following count as failures:
  - A body that is not readable as gzip
  - A truncated body. dart:io decompresses a truncated gzip up to where it ends without raising an error, so the trailing ISIZE (the decompressed length) is checked against the result. As a consequence, a gzip made of several members is not decompressed either
  - A body larger than 64 MB once decompressed, a safeguard against running out of memory
- **Codings not asked for**: A response compressed with anything but gzip, such as `br`, is returned and stored as before
- **ETag**: nginx and Apache give the compressed representation a different ETag. Right after upgrading to this version, the first revalidation may answer `200` instead of `304`. On some servers (some versions of Apache mod_deflate, for example) the ETag of the compressed representation never matches `If-None-Match`, so `304` may not come back afterwards either. If the revalidation traffic matters, review the upstream settings or set `enableUpstreamCompression: false` (not verified)
- **CPU**: Decompression uses the native zlib in dart:io

### Uncompressed Option

- **Disabling**: With `enableUpstreamCompression: false`, the proxy sends `Accept-Encoding: identity`, as 0.19.0 and earlier did. A response the upstream compresses anyway is returned and stored with its declared `Content-Encoding`
- **Use case**: When the upstream's compression misbehaves, or to inspect the traffic directly

## [8] Cache Consistency

### Cache-Control Support and Fallback Strategy

#### Online Principles

- **Upstream first**: When online, the proxy forwards requests including GET/HEAD to the upstream server
- **Browser-driven request suppression**: Whether a request is skipped because of Cache-Control is delegated to the WebView / browser HTTP cache
- **Role of proxy cache**: The proxy cache is not an online optimization layer. It is limited to substitute responses while offline or while the upstream is unreachable (connection failure or timeout)

#### Storage Policy

- **Stored responses**: Successful GET responses are eligible for storage
- **no-store**: Do not persist the response, unless the path matches `ProxyConfig.forceCachePaths` (see below)
- **max-age / s-maxage / Expires**: Used for internal TTL calculation of cache entries
- **no-cache / must-revalidate**: Retained as metadata for saved entries, but not used by the proxy to suppress online forwarding
- **default TTL**: Apply the configured Content-Type-based default TTL when none of the above are present
- **Storage failure**: A response that was received from the upstream is returned even when it cannot be stored. The response itself is valid, so a storage failure never discards it; the failure is reported through `ProxyEventType.errorOccurred`
- **Set-Cookie**: `Set-Cookie` and `Set-Cookie2` are removed from the stored headers, so that no session stays on the device. The response returned to the WebView keeps them (see section [14] for the relay path). A response served from the cache never carries `Set-Cookie` or `Set-Cookie2`, including entries stored by 0.25.0 and earlier. Those entries are not rewritten, so their `Set-Cookie` stays on the device until they pass their stale period and are removed, or `clearCache()` removes them
- **User-scoped responses**: Whether they are stored, and who they are served to, follows "User-Scoped Responses (cacheUserScopedResponses)" below

#### Fallback Eligibility

1. **When offline**: Return cached entries only when they are fresh or stale
2. **When the upstream is unreachable**: Use a fresh or stale cached entry as a substitute response when the upstream could not be reached. Connection refused, name resolution failure, a connection dropped mid-request, a TLS handshake failure, a failure to parse the upstream response, and exceeding the request timeout are all covered. It does not apply once the upstream has returned a complete status line and headers (including 4xx / 5xx)
3. **On HTTP 4xx**: Return the upstream 4xx response as-is and do not switch to proxy cache
4. **On HTTP 5xx**: Return the upstream 5xx response as-is and do not switch to proxy cache
5. **When expired**: Do not return entries whose stale period has also elapsed
6. **When the owner differs**: A user-scoped response stored with an owner tag is returned only while that owner is current ("User-Scoped Responses" below). This applies to 1 and 2 alike, and while the upstream is cut off (section [10], "Upstream Circuit Breaker")
7. **Upstream unreachable with no eligible cache**: GET/HEAD returns 504. A GET page navigation receives the HTML 504 page (replaceable via `ProxyConfig.gatewayTimeoutHtml`), any other GET receives `ProxyConfig.offlineMissResponse`, and HEAD receives a 504 without a body. Mutating requests are queued as before

#### Storing Despite no-store (forceCachePaths)

A web system that sends `no-store` on every response leaves the default policy with nothing to serve offline. Paths listed in `ProxyConfig.forceCachePaths` are stored even when the response says `no-store`.

- **Default**: Empty. Without an entry, `no-store` keeps its usual meaning
- **No global switch**: Storage has to be opted into per path; `no-store` handling cannot be relaxed proxy-wide
- **Scope**: Only `GET` responses with status 200
- **Notation**: See "Path Pattern Notation Used by Configuration" in section [1]

Even on a match, a response is skipped when keeping it would leak or corrupt per-user state:

| Skip condition | Reason |
| --- | --- |
| The response carries `Set-Cookie` | The session would persist on the device and be replayed later |
| The response carries `Vary` (unless it names `Accept-Encoding` alone) | The cache key is the normalized URL alone and cannot honour request-header variance |
| The request carried `Authorization` | The response belongs to one user |

A skipped response raises `ProxyEventType.cacheSkipped` with the reason (`set-cookie` / `vary` / `authorization`), so a path that never becomes available offline can be diagnosed. A response without `no-store` is decided by the ordinary storage policy, so neither the check nor the event applies to it.

**Why `Vary: Accept-Encoding` is not a skip condition**: the proxy sends the same `Accept-Encoding` (`gzip` by default, `identity` when compression is disabled) on every upstream request it makes — forwarding, queue resend and warmup alike — and decompresses gzip before storing, so only one variant can ever come back and skipping on `Accept-Encoding` protects nothing. Tomcat, nginx and Apache, meanwhile, all add that `Vary` by default once compression is enabled, so treating it as a skip condition removes the screen's HTML, JS and CSS from storage in one go. The value is split on `,` and compared without surrounding whitespace or case; a `Vary` naming `*` or any other header is still skipped.

**Freshness**: A server that sends `no-store` usually sends something like `no-store, max-age=0, must-revalidate`. Honouring those directives would make the entry stale the moment it is stored, leaving only the stale window for offline use. Since the decision to store was already overridden by configuration, the expiry follows configuration too: for a matching path, `s-maxage`, `max-age` and `Expires` are ignored and `cacheTtl` decides the TTL.

**Storage note**: `no-store` exists to ask that a response never be written to storage. The response cache is encrypted by default (section [16], "Encrypting the Response Cache"). With `encryptResponseCache` switched off, the body of a listed path stays on the device in the clear. Even when encrypted, the box keys (the SHA-256 of the URL) stay readable, so weigh what the screen contains, and the impact of a lost device, before listing it.

#### User-Scoped Responses (cacheUserScopedResponses)

The cache key is the URL alone ("Cache Key"), so storing a response whose content depends on who is signed in would serve it offline, unchanged, to another user of a shared device.

- **Criteria**: Whether a response is user-scoped is decided as follows
  - Always user-scoped: a response carrying `Set-Cookie` or `Set-Cookie2`, and a response whose `Cache-Control` contains `private` (including `private="..."`)
  - A response for which the proxy sent `Authorization` upstream. Only an actual send counts; it is never sent to a mirrored origin (`mirroredOrigins`)
  - A response for which the proxy sent a `Cookie` header upstream. Cookies from the cookie jar and the WebView cookies allowed by `forwardWebViewCookieNames` (section [14], "Cookie Header") count. The proxy's access token cookie is never sent upstream and does not count
  - However, when the only reasons are sending `Authorization` or `Cookie`, and the response's `Cache-Control` contains `public`, the upstream allows sharing it, so the response is not user-scoped. Following RFC 9111 section 3.5, `public` is the only such mark: `s-maxage` and `must-revalidate` allow sharing on the premise of revalidation, which this proxy does not do when it serves from the cache offline, so they do not count (a personal HTML page with `max-age=0, must-revalidate`, for example, is user-scoped)
  - Even with `public`, a response whose `Vary` names `Cookie`, `Authorization` or `*` is user-scoped, because its content depends on the credentials
- **With cookie sessions**: Once the upstream keeps its session in a cookie, the cookie jar is sent with almost every request, so nearly every response, static resources included, is user-scoped unless the upstream marks it `public`. With `cacheUserScopedResponses: false`, practically nothing is cached after sign-in. When responses are kept per owner, those static resources too must be fetched again by the new user after the user changes before they can be served offline
- **`cacheUserScopedResponses: false`**: User-scoped responses are not stored. `ProxyEventType.cacheSkipped` is raised with `reason: userScoped`. It is not raised for a response that would not be stored anyway because of its status or `no-store`
- **`cacheUserScopedResponses: true` (default) with `queueOwnerResolver`**: The owner current before the request was sent upstream (the same HMAC as in "Owner of Queued Requests" in [5]) is stored in the metadata as the owner tag (`ownerTag`). When there is no owner yet, the fixed value `none` for "no owner" is stored instead; it cannot equal an HMAC or an unresolved owner
  - **When it is served**: An entry with a tag is served only while the current owner equals the tag (compared for equality; while there is no owner yet, the current owner is compared as `none`). When it differs, or when the proxy was started without `queueOwnerResolver`, the lookup is a miss without reading the body, and `ProxyEventType.cacheMiss` is raised with `reason: ownerMismatch`. This holds for every cache read: offline, upstream unreachable and while the upstream is cut off
  - **An unresolved owner** (`ownerUnresolved`; "When the Owner Cannot Be Determined" in [5]) is treated as an owner of its own. What it stores carries its tag and is served until the owner changes (a sign-in, `restoreCookies()` or `clearCookies()` giving another value). Entries tagged with the previous owner are not served
  - **When the owner changes during the fetch**: When a sign-in or `restoreCookies()` starts between sending the request upstream and storing the response, when one was in progress, or when the current owner changed, the cookies sent and the owner may belong to different users, so the response is not stored. `cacheSkipped` is raised with `reason: ownerChanged`. The WebView still receives the response. A response that arrives while the response cache is opening and is held is checked the same way up to when it is stored after the cache is open ("When the Cache Is Opened")
  - **Before anyone has signed in**: There is no current owner, so the response is stored with the tag `none`. It is served only while there is no owner, and no longer once an owner is set by a sign-in or similar, or the owner becomes unresolved through `clearCookies()` or similar. This keeps the screens fetched before the first sign-in usable until someone signs in
- **Without `queueOwnerResolver`**: As in 0.25.0, user-scoped responses are stored without a tag and served to anyone
- **Entries without a tag**: Entries of responses that are not user-scoped, and entries stored by 0.25.0 and earlier, are served to anyone as before
- **Same URL**: The tag is not part of the cache key. There is one entry per URL, and another owner fetching the URL replaces it
- **`forceCachePaths`**: The safety exclusions (`set-cookie`, `vary`, `authorization`) are unchanged. A response not excluded by them (such as one fetched with cookies) is stored under the rules above
- **Not exposed**: The tag is not included in `CacheEntry`, `getCacheList()`, `getCacheStats()` or events

#### Warmup

- **Cookies**: The cookie jar is sent, exactly as on the forwarding path. Without it, a resource that requires authentication cannot be warmed up
- **Storage decision**: The same rules as forwarding apply. A response fetched with cookies from the cookie jar is user-scoped, and with `queueOwnerResolver` it carries the tag of the owner current when the fetch started ("User-Scoped Responses")
- **Accept-Encoding**: The same value as on the forwarding path is sent, and a gzip body is decompressed before it is stored (section [7]), so that the stored response cannot differ between the two routes
- **Following references**: `warmupCache(followReferences: true)` also fetches the resources referenced by the warmed HTML and CSS
  - In HTML, `<script src>`, `<link href>`, `<img src>` and the `url()` / `@import` references inside `<style>` elements are covered
  - In CSS (`text/css`), `url()` and `@import` are covered. A URL inside a comment is not fetched
  - A `<link>` counts only when its `rel` names a resource (`stylesheet`, `preload`, `prefetch`, `icon`, `apple-touch-icon`, `manifest` and the like). `canonical` and `alternate` point at another page and are skipped
  - HTML is followed one level only, and only for HTML listed in `paths`. What an HTML page fetched as a reference refers to in turn is not followed
  - A stylesheet is followed further, whether HTML referenced it or it was listed in `paths`. Chains such as HTML → CSS → font are followed up to 4 levels counted from the listed path. The limit keeps deep `@import` nesting, or a server that answers every reference with a new URL, from making the warmup endless
  - Same-origin resources and resources on an origin listed in `mirroredOrigins` are covered; a listed origin's resource is fetched through the relay path. Any other origin, `data:`, `javascript:`, `mailto:` and `blob:` are skipped
  - A shared resource is requested only once
  - Extraction is a best-effort regular expression scan. **A URL assembled by JavaScript at runtime is out of reach**, and nothing is extracted from a body that cannot be decompressed or is compressed with a coding the proxy does not ask for, such as br (the entry itself is still stored intact)
  - `WarmupEntry.referencedFrom` names the HTML or CSS that referenced each entry
- **Default**: `followReferences` is `false`, keeping the previous behaviour of fetching only the listed paths

#### Cache Expiration Calculation Priority

1. **Cache-Control: s-maxage** (treated as proxy-side TTL)
2. **Cache-Control: max-age**
3. **Expires** header
4. **Default TTL from `ProxyConfig.cacheTtl`**

A value that cannot be read as a date, such as `Expires: 0`, is ignored and the default TTL applies. Letting the parse failure escape the storage step would turn an upstream 200 into a forwarding failure, answering 504 and counting against upstream reachability.

For a path matching `ProxyConfig.forceCachePaths`, steps 1 to 3 are skipped and the default TTL in step 4 applies.

#### Conditional Request Support

- **If-Modified-Since / Last-Modified**: Forward upstream unchanged when the browser sends them
- **If-None-Match / ETag**: Forward upstream unchanged when the browser sends them
- **304 Not Modified**: Treat as the normal browser/upstream flow rather than a proxy-side online cache-hit decision

### Storage Format

The response cache is split across two Hive boxes (see "Data Stored on the Device" in [1] for their names).

| Box | Content | How it is read |
| --- | --- | --- |
| Metadata (`proxy_cache_index_secure`; `proxy_cache_index` when not encrypted) | Status code, stored time (`createdAt`), expiry (`expiresAt`), Content-Type, body size (`sizeBytes`). For a user-scoped response, the owner tag (`ownerTag`; "User-Scoped Responses"). Entries stored by 0.25.0 and earlier have none and are handled as before | An ordinary box. Every entry is loaded into memory when it opens (a few hundred bytes each) |
| Body (`proxy_cache_body_secure`; `proxy_cache_body` when not encrypted) | Headers (without `Set-Cookie` and `Set-Cookie2`), body | A LazyBox. An entry is read from the file when it is served from the cache |

- **Why two boxes**: An ordinary Hive box loads every entry when it opens (and decrypts every entry when encrypted) and keeps them in memory until it closes. With bodies included this can reach hundreds of megabytes, so bodies are read only when needed. Removing expired entries, removing entries beyond `cacheMaxSize`, `getCacheStats()` and `getCacheList()` use the metadata alone
- **Body**: Stored as bytes, with no character conversion
- **Write order**: A store writes the body, then the metadata; a removal deletes the metadata, then the body. Replacing an entry deletes the old metadata first. An interruption never leaves metadata without its body, or a new body paired with old metadata. A read during a replacement treats the entry as missing
- **Records found in only one box**: Removed at startup. A body alone is left when a write or a removal stops halfway; metadata alone is left, for example, when Hive truncates only one of the boxes because it does not match the key. This is skipped when another instance already has the boxes open, so that a write in progress is not mistaken for a leftover
- **Concurrent writes**: Stores and removals run one at a time (see "Capacity Limit" in [16])
- **Deletion**: Hive deletes logically. A deleted entry stays in the file until Hive compacts it automatically

#### When the Cache Is Opened

Even with bodies read one at a time, Hive reads and checks the whole file when it opens a box, so opening takes time in proportion to the size of the cache ("Encrypting the Response Cache" in [16]). The response cache is therefore not opened during storage initialization in `start()`; it is opened in the background after `start()`, which returns without waiting.

- **An online GET while the cache is opening**: It is forwarded upstream and the response is returned without waiting for the cache to open. Storing is not dropped: the response is held and stored in the background once the cache is open (from 0.26.2; up to 0.26.1 it was not stored). Whether to store it (the storage policy, `cacheMaxSize`, "User-Scoped Responses") is decided as usual when the response arrives
  - **The same URL**: When another response to the same URL arrives while one is held, only the newer one is stored. When a response to the same URL that arrives after the cache is open is stored first, the older held one is not stored
  - **Owner**: The owner of a user-scoped response is checked again before storing. When a sign-in or `restoreCookies()` starts, or the owner changes, after the response was held, it is not stored, and `ProxyEventType.cacheSkipped` (`reason: ownerChanged`) is raised
  - **Memory limit**: The bodies held may total up to 16 MiB. A response beyond that is not stored, and `ProxyEventType.cacheSkipped` (`reason: cacheOpening`) is raised. An older response to the same URL that was held is not stored either, so that the older content is not kept in its place
  - **Stopping and restarting**: When `stop()` starts, or the proxy is started again, before the held responses are stored, they are dropped without being stored (no event is raised). The same applies when the cache cannot be opened. `stop()` waits for storing under way to end before closing the boxes
  - **Failure to store**: It is reported with `ProxyEventType.errorOccurred` (`phase: cacheResponse`)
- **A request answered from the cache while it is opening** (offline, upstream unreachable, upstream timeout): It waits for the cache to open and for the held responses to be stored. The limit is `requestTimeout` when offline, and the time left until `requestTimeout` from when the request was received after a forward upstream (so the wait upstream and the wait for the cache together stay within `requestTimeout`). After that, the cache is searched as it stands if it is open, and treated as empty if it is not
- **Cache APIs** (`clearCache()`, `clearExpiredCache()`, `clearCacheForUrl()`, `getCacheList()`, `getCacheStats()`, `warmupCache()`): They wait for the cache to open and for the held responses to be stored before running. So `clearCache()` and `clearCacheForUrl()` called while the cache is opening never have a held response written back after they delete
- **Waiting for the cache**: `cacheReady` completes once the cache is open and the held responses are stored. Use it before showing a screen offline right after startup
- **When the cache cannot be opened**: The proxy keeps running without the response cache and reports it with `ProxyEventType.errorOccurred` (`phase: cacheOpen`); `start()` does not fail, since the responses can be fetched again. Hive still reports the exception as an unhandled zone error after the proxy has caught it
- **Stopping and failed starts**: `stop()` waits for the opening to finish before closing the boxes, and interrupts the migration (below) if it is under way. Hive's opening of a box itself cannot be interrupted, so a `stop()` right after startup may wait until it ends (a few seconds for 200 MB). A failed start likewise interrupts and waits, then closes only the boxes this opening opened. It stays in the starting state while waiting, so another `start()` is refused
- **Several instances**: The response cache boxes are shared by the instances, so they are opened by one instance at a time

#### Migrating from 0.21.0 and Earlier

Up to 0.21.0, each entry kept its metadata and body in one value in `proxy_cache` (plain) or `proxy_cache_secure` (encrypted). They are moved into the new pair as follows when the response cache is opened (see "When the Cache Is Opened" above; in the background after `start()`).

- The source is opened for reading one entry at a time, so the whole cache is never loaded into memory
- Once the move is done, the source file is deleted
- An entry that cannot be moved is dropped and the rest keep moving; the count is reported at the end (`ProxyEventType.errorOccurred`, `failedCount`). `phase` is `cacheEncryptionMigration` when moving into the encrypted pair and `cacheFormatMigration` when moving into the plain pair
- When the destination already has the same key, the one with the later stored time (`createdAt`) is kept, since both can receive entries while the encryption setting is being switched
- With `encryptResponseCache` off, `proxy_cache_secure` is deleted without being restored in plain form
- **Interruption**: When `stop()` is called or the start fails, the move is checked before each entry and stops. The source file is kept rather than deleted, and the rest is moved the next time the cache is opened. Entries already moved also stay in the source, but the one with the later stored time is kept when the destination has the same key, so nothing is duplicated
- For the time the move takes, see "Encrypting the Response Cache" in [16]

### Cache Key

- **Value**: The SHA-256, in hex (64 characters), of the normalized upstream URL
- **Normalization**: The scheme and the authority (user info, host and port) are lowercased, runs of slashes in the path are collapsed into one, and the query is appended as is (not sorted). The fragment is dropped. Everything else follows what Dart's `Uri.parse` produces. A URL that cannot be parsed is lowercased as a whole
- **The URL itself is not stored**: Collisions are not checked. `CacheEntry.url` is an empty string
- **No user in the key**: Request headers and cookies are not part of the key. User-scoped responses are matched by their owner tag instead ("User-Scoped Responses")

## [9] Content Type and Character Encoding

### Content-Type Processing

- **Upstream Priority**: Prioritize upstream server's Content-Type header
- **Character Encoding Completion**: Automatically append `charset=utf-8` if character encoding is unspecified for text-type Content-Type
- **Default**: Use `application/octet-stream` if Content-Type is completely unspecified

## [10] Offline Response

### Online / Offline Decision

- **Signal**: Uses the link-layer connectivity reported by `connectivity_plus`. It does not guarantee that the upstream server is reachable
- **At startup**: `start()` reads the current connectivity to establish the initial value. The wait is capped (500 milliseconds); when the cap is exceeded or connectivity cannot be read, the proxy stays online as the safe default
- **After startup**: The decision is updated on every connectivity change event. If a change event arrives while the startup read is still pending, the change event wins
- **On coming back online**: Queue draining starts

### Upstream Circuit Breaker

Link-layer connectivity does not prove that the upstream is reachable. When the device is attached to a store Wi-Fi whose uplink is down, sits behind a captive portal, or the upstream server alone is stopped, every request would wait for `requestTimeout` before falling back. Upstream reachability is therefore tracked separately.

| State | Meaning | Request handling |
| ----- | ------- | ---------------- |
| closed | The upstream is reachable | Forwarded to the upstream as usual |
| open | The upstream is unreachable | Not forwarded; answered from cache or stored in the queue immediately |
| halfOpen | A probe is in flight | Only the probe reaches the upstream; other requests are handled as in `open` |

- **What counts as a failure**: Only attempts that could not reach the upstream, such as connection failures, name resolution failures, TLS handshake failures and timeouts. A 4xx or 5xx response proves the upstream is alive, so it resets the counter instead
- **Opening condition**: The circuit opens once consecutive failures reach `ProxyConfig.upstreamFailureThreshold` (defaults to 3; `0` disables it). Failed queue resends and failed warmups count as well as forwarded requests. A queue resend that could not establish a connection at all (a refused connection, for instance) counts too
- **While open**: Nothing is forwarded upstream; queue draining and warmup pause until the upstream comes back
- **Waiting for a free connection slot**: Waiting on the proxy's own limit of concurrent upstream connections is caused by proxy congestion, so it does not count as an upstream failure
- **Probing**: Sends `ProxyConfig.upstreamProbeMethod` (defaults to `HEAD`) to `ProxyConfig.upstreamProbePath` (defaults to `/`) with `ProxyConfig.upstreamProbeTimeout` (defaults to 3 seconds), spaced by `ProxyConfig.upstreamProbeBackoffSeconds` (defaults to [1, 2, 5, 10, 30] seconds). Any response counts as reachable regardless of status code
- **Link-layer events**: Regaining link-layer connectivity triggers an immediate probe but is never the sole basis for the decision. No probe runs while the link layer is down
- **Events**: `ProxyEventType.upstreamCircuitOpened` on opening and `ProxyEventType.upstreamCircuitClosed` on closing
- **Diagnostics**: `getDiagnostics()` exposes the following values
  - `isOnline`: The link-layer online decision
  - `onlineDecisionSource`: What `isOnline` is based on (`initial` for the value read at startup, `linkLayer` for a change event)
  - `isUpstreamReachable`: Whether requests can actually be forwarded, reflecting both the link layer and the circuit breaker
  - `upstreamCircuitState`: The circuit breaker state
  - `consecutiveUpstreamFailures`: Consecutive attempts that could not reach the upstream (probe failures excluded)
  - `lastUpstreamSuccessAt`: When the upstream was last reached

### Response Types and Headers

This section describes offline responses. Upstream-unreachable fallback follows the same cache selection rules, but the debug header contract is defined only for offline responses.

Upstream-unreachable responses behave as follows. `X-Offline` is not added because the link layer is up.

- **When a cached entry is served instead**: Treated the same as a response the upstream returned while online; no extra header is added
- **When no cached entry can be served**: `X-Offline-Source: none` is added so the response can be told apart from a 504 the upstream itself returned
- **While the circuit breaker is open**: Requests take the same path as offline ones, so the headers in this section (including `X-Offline: 1`) apply as written

Add custom headers for debugging to offline responses:

#### On Cache Hit

- **Status**: 200 OK
- **Custom Headers**:
  - `X-Offline: 1`
  - `X-Offline-Source: cache`
  - `X-Cache-Status: hit` (cache within expiration)
  - `X-Cache-Status: stale` (cache expired but used because offline)
- **Content**: Return cached response as-is

#### On Fallback (page navigation)

- **Applies to**: Requests with `Sec-Fetch-Mode: navigate`, or with `text/html` in `Accept`
- **Status**: 200 OK
- **Headers**: `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`
- **Custom Headers**: `X-Offline: 1`, `X-Offline-Source: fallback`
- **Content**: Pre-prepared fallback page (replaceable via `ProxyConfig.offlineFallbackHtml`). The built-in page carries a retry button, plus the auto-reload script when its condition is met (see Auto-reload of the Fallback Page)
- **Why `no-store`**: Keeps the WebView from showing a stored fallback page again on history navigation

#### Upstream unreachable (page navigation)

- **Applies to**: A page navigation while the link layer is up but the upstream cannot be reached and no cached entry can be served
- **Status**: 504 Gateway Timeout
- **Headers**: `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`, `X-Offline-Source: none`, `Connection: close`
- **Content**: Built-in 504 page (replaceable via `ProxyConfig.gatewayTimeoutHtml`). The built-in page carries a retry button, plus the script depending on the auto-reload settings
- **Why an explicit `Content-Type`**: A body passed as a bare string makes shelf attach `application/octet-stream`, which a WebView may fail to treat as a page

#### When Unsupported (anything but a navigation)

- **Applies to**: `fetch`, `XMLHttpRequest`, images, stylesheets and other subresource requests
- **Status**: 504 Gateway Timeout (configurable via `ProxyConfig.offlineMissResponse`)
- **Custom Headers**: `X-Offline: 1`, `X-Offline-Source: none`
- **Content**: `{"offline":true}` (configurable via `ProxyConfig.offlineMissResponse`)
- **Why**: Answering a subresource with 200 and HTML looks like a success to the web app and then fails while parsing, so a failed load cannot be handled

#### When Queued (update requests)

- **Applies to**: POST / PUT / PATCH / DELETE while offline or while the upstream is unreachable
- **Status**: 202 Accepted (configurable via `ProxyConfig.queuedResponse`)
- **Custom Headers**: `X-Offline-Queued: 1`, `X-Offline-Queue-Id: <queue id>`, `Connection: close`
- **Content**: `{"queued":true}` (configurable via `ProxyConfig.queuedResponse`)
- **Why**: The upstream has not processed the request yet, so the web app must be able to tell it apart from a real success. The headers are always added, even when the body is customized, so the decision never depends on the body
- **When storing fails**: Answers with 503, `{"queued":false}` and `X-Offline-Queued: 0`. Presenting an unsaved request as a success would lose it silently. When the queue would exceed `queueMaxCount` or `queueMaxBytes`, the answer is also 503 with `X-Offline-Queued: 0`, but the body is `{"queued":false,"error":"queue_full"}`, so it can be told apart from unusable storage ("Queue and Request Body Limits" in [5]). When the lock for adding to the queue cannot be acquired within 30 seconds, the body is `{"queued":false}` as for unusable storage. In both of these cases `errorOccurred` (`phase: queueSave`) is raised. When a request with the same idempotency key but another owner or content is queued, the answer is `422` with `{"queued":false,"error":"idempotency_key_conflict"}` ("Key conflicts" in [6])

#### Request body too large (update requests)

- **Applies to**: A request whose body exceeds `ProxyConfig.maxRequestBodyBytes` (default 10 MiB), online or offline
- **Status**: 413 Payload Too Large
- **Headers**: `Content-Type: application/json; charset=utf-8`, `Cache-Control: no-store`, `X-Offline-Queued: 0`, `Connection: close`
- **Content**: `{"queued":false,"error":"request_body_too_large"}`
- **Why**: The request is neither forwarded nor queued. Sending it later would be just as large, so it is not resent ("Queue and Request Body Limits" in [5])

#### Update requests answered with an upstream 5xx

- **Status and body**: The upstream response is returned as-is
- **Custom Headers**: `X-Offline-Queued: 1` and `X-Offline-Queue-Id` are added only when the request was stored for resend
- **Why**: Without that marker the web app cannot tell that the proxy will resend, and a person may end up submitting the same request twice

### Auto-reload of the Fallback Page

The offline fallback page is answered with `200`, so the WebView's error callbacks (`onWebResourceError` / `onHttpError` in webview_flutter, `onReceivedError` / `onReceivedHttpError` in flutter_inappwebview) never fire, and proxy events never reach the page on screen. The pages the proxy generates therefore read `statusPath` on their own origin and recover by themselves.

#### When the Script Is Inserted

| Page | Condition |
| ---- | --------- |
| Fallback page (200) | `statusPath` is not empty and `enableOfflinePageAutoReload` is on |
| 504 page | `statusPath` is not empty and any of `enableOfflinePageAutoReload`, `enableAutoReloadContinuation` or `enableGatewayTimeoutAutoReload` is on (even when it does not monitor, the page processes the marker so the consecutive count of automatic reloads resets correctly) |

- A built-in page carries the script only when the condition is met. It carries the retry button regardless
- A replacement page receives the script only where `ProxyConfig.recoveryScriptPlaceholder` (`<!--offline-web-proxy:recovery-->`) appears. When the marker appears more than once, only the first occurrence receives the script and the rest become empty strings, because two copies on one page would reset each other's reload count. When the condition is not met every marker is replaced with an empty string, and HTML without the marker is returned unchanged
- The script is inserted as a plain inline script, without `type="module"` or `defer`. Embedded values go through `jsonEncode`, and `<` plus the line separator characters are replaced with JavaScript Unicode escapes
- The script does nothing in a WebView with JavaScript disabled. Inside an iframe, each frame acts on its own

#### Activation and Monitoring Rules

- The script acts only when `document.readyState` is `loading` at run time, so a copy inserted into another page after loading does nothing. Matching the URL is not used, because dart:io normalizes the request URL
- When the script runs more than once on the same page, every run after the first does nothing
- Status reads are chained with `setTimeout` and never overlap. Each read times out after the poll interval (at least one second)
- A read counts as failed, and never triggers a reload, when the answer is not 2xx, the JSON cannot be parsed, `isUpstreamReachable` is not a boolean, the network fails or the read times out. While reads keep failing, the interval doubles up to 30 seconds (or the poll interval, if longer)
- After calling `location.reload()` the page stops its timers and never calls it again
- For `requestTimeout` plus 30 seconds after `beforeunload`, a reload is put off and re-evaluated on the next cycle, so a navigation started from the page is not cancelled. A navigation that never replaces the page (a `204` response, a download, a navigation stopped by the app, an external scheme) delays the reload for that long as well. A navigation that takes longer can still be cancelled. Whether WKWebView on iOS fires `beforeunload` has not been verified
- A page restored from bfcache (`pageshow` with `persisted`) restarts monitoring without re-evaluating the marker, the navigation type or `readyState`. The fallback page restarts in "awaiting recovery"; the 504 page restarts in "monitoring" only when `enableGatewayTimeoutAutoReload` is on (it never returns to continuation), and the stored consecutive count is kept. The record of `beforeunload` is cleared
- Recovery from a stopped proxy or a changed port is the job of `ProxyLifecycleGuard`

#### State Transitions

The fallback page starts in "awaiting recovery". The 504 page starts in "continuation" when it was reached by an automatic reload and continuation is on, in "monitoring" otherwise when `enableGatewayTimeoutAutoReload` is on, and does not monitor at all in any other case.

| State | Condition | Next state |
| ----- | --------- | ---------- |
| Monitoring | Read `isUpstreamReachable: false` | Awaiting recovery |
| Awaiting recovery | Read `true` twice in a row (a `false` or a failed read in between restarts the count) | Awaiting queue |
| Continuation | Read `true` after waiting ten seconds | Awaiting queue |
| Continuation | Read `false` | Awaiting recovery |
| Awaiting queue | Read `false`, or a read failed | Awaiting recovery |
| Awaiting queue | The last read succeeded, and either `queueLength` is zero or `autoReloadQueueWaitTimeout` has passed since entering this state | Reload decision |
| Reload decision | Less than `requestTimeout` plus 30 seconds has passed since `beforeunload` | Stay in awaiting queue and decide again on the next cycle |
| Reload decision | The consecutive count of automatic reloads is below the limit (three) | Save the marker and reload |
| Reload decision | The consecutive count of automatic reloads reached the limit | Stop, leaving only the retry button |

- A failed read in monitoring, awaiting recovery or continuation leaves the state unchanged (awaiting recovery only restarts its count of consecutive `true` reads)
- The queue wait is measured from entering "awaiting queue" and discarded when the page returns to "awaiting recovery"
- "Twice in a row" is a waiting time, not a check that the upstream answered. When only the link layer dropped and returned while the circuit breaker stayed closed, no probe runs, so the first reload can end in a 504
- A 504 page that reads `true` from the moment it is shown does not reload unless it is in continuation

#### Consecutive Count of Automatic Reloads and Marker

- `sessionStorage` holds the marker (the time just before a reload) and the consecutive count of automatic reloads, under a key made of `__offline_web_proxy_recovery:` followed by the path and query
- When a proxy page loads, it counts as the result of an automatic reload if the navigation type is `reload` and the difference between `performance.timeOrigin` and the marker is between -1 and 10 seconds; the count then increases, otherwise it resets to zero. Without `performance.timeOrigin`, the difference from `Date.now()` must be within `requestTimeout` plus 30 seconds. Without Navigation Timing Level 2, the navigation type is read from `performance.navigation.type`
- The marker is always removed on load. The retry button never saves a marker, so manual reloads are not counted
- A successful automatic reload that shows the real screen is not counted (the count resets the next time a proxy page is shown)
- Keys of other URLs not updated for ten minutes are removed
- Without `sessionStorage`, nothing is counted and continuation does not run
- When an automatic reload passes through a redirect and lands on another URL, continuation does not act for that one reload. A 504 page reached that way keeps only its retry button unless `enableGatewayTimeoutAutoReload` is on

#### Request Log

- To keep monitoring from flooding the log, `GET` / `HEAD` requests to `healthCheckPath` and `GET` requests to `statusPath` are omitted from the request log. The admin API and other methods on the same paths are still logged (see [18])

### Processing Cache-Control Response Headers

Preserve original Cache-Control header as much as possible even in offline responses:

- **Original Retention**: Save original value in `X-Original-Cache-Control` header
- **Expiration Display**: Add `Cache-Control: no-cache` for expired cache
- **Diagnostic separation**: Carry fallback reason in diagnostic headers or events instead of rewriting Cache-Control semantics

## [11] Root Path Processing

### Path Interpretation

- **Handling `/`**: Process root path `/` as-is, do not automatically redirect to `index.html`
- **Reason**: Should not be changed on proxy side as it depends on upstream server routing configuration

## [12] Range Request: Not Supported

### Reason for Non-Support

- **Implementation Complexity**: Partial request processing is complexly intertwined with cache mechanism
- **Limited Use**: Mainly used for video streaming, etc., low necessity in general web apps
- **Alternative**: Cache entire content and partially use on client side

## [13] ServiceWorker: Not Supported

### Reason for Non-Support

- **Avoid Conflict**: If both ServiceWorker and proxy server exist, request processing may conflict
- **Complexity**: Management of ServiceWorker registration/update/deletion is complex
- **Alternative**: Proxy server substitutes for ServiceWorker role

## [14] Header Rewriting Granularity

### Hop-by-hop Headers

- **Processing**: Fixed drop (remove headers valid only between proxies like Connection, Upgrade)

### Authorization Header

- **passthrough**: Forward as-is
- **inject**: Inject configured authentication information
- **off**: Remove header
- **mirror relay**: Removed when relaying to a `mirroredOrigins` entry, so credentials held for the configured origin never reach a third party

### Cookie Header

- **jar**: Use cookies managed by Cookie Jar
- **passthrough**: Forward cookies from client as-is
- **off**: Remove Cookie header
- **mirror relay**: When relaying to a `mirroredOrigins` entry, only jar entries matching the relayed domain are sent and the client's own `Cookie` header is discarded
- **WebView cookies**: Forwarding to the configured origin and resending from the queue send the Cookie Jar's cookies plus only those WebView cookies whose name is in `ProxyConfig.forwardWebViewCookieNames` and is not in the jar (for a shared name, the jar's value wins). The default is empty, so no WebView cookie is sent. Any page served through the proxy can set cookies on the proxy origin with `document.cookie`, so this keeps a page from planting a cookie the upstream trusts
  - Names are compared case-sensitively. `{'*'}` alone sends every cookie except the access token (the behavior of 0.25.0 and earlier)
  - The access token cookie (`OfflineWebProxy.accessTokenCookieName`) is never sent, whatever the setting ([2])
  - To keep sending a cookie that a page sets in JavaScript, list its name
  - A `Cookie` header split across several lines is joined with `; ` into one value before filtering. Forwarding and storing in the queue use the same value
  - Known limitation: A value containing `,` within one line is not split and is treated as the value of that name (unlisted content inside the value of a listed name is not told apart). Browsers allow `,` in values set with `document.cookie`, and dropping such cookies would break values used in practice
  - Known limitation: The `Cookie` of a request queued by 0.25.0 or earlier may hold several lines already joined with `,`, which cannot be told apart when it is resent
  - Migration note: A cookie that "Acceptance Rules for Upstream Set-Cookie" in [4] kept out of the Cookie Jar (for example a `Secure` cookie from an `http` upstream) reached the upstream through the WebView up to 0.25.0, but is no longer sent upstream from 0.26.0. You can confirm that it was not saved from `reason` and `cookieName` of `errorOccurred` (`operation: cookieSave`)

### Set-Cookie Header

- **capture**: Save cookies in Cookie Jar (a cookie breaking "Acceptance Rules for Upstream Set-Cookie" in [4] is not saved)
- **passthrough**: Pass through as-is
- **Multiple Set-Cookie headers**: A response received from the upstream passes each `Set-Cookie` to the WebView on its own line, because a browser takes only the first cookie from a single `Set-Cookie` line
- **Responses from the cache**: The `Set-Cookie` and `Set-Cookie2` stored with the response are not returned, so a session the upstream updated after caching is not overwritten with an old value. The cookies were already saved to the Cookie Jar when the upstream sent them. From 0.26.0, `Set-Cookie` and `Set-Cookie2` are also removed from the headers stored in the response cache ("Storage Policy" in [8])
- **mirror relay**: A `Set-Cookie` received while relaying to a `mirroredOrigins` entry is not returned to the WebView; it is only saved to the Cookie Jar (unless it breaks the acceptance rules). The WebView would store it as a cookie of the proxy origin and send it with requests to the configured origin too. The same applies when a redirect from the relayed origin is rewritten to a proxy URL

### Origin/Referer Headers

- **replace**: Rewrite to upstream server's origin
- **passthrough**: Forward as-is
- **remove**: Remove header
- **mirror relay**: Removed when relaying to a `mirroredOrigins` entry, because the value only names the proxy's loopback URL and means nothing to the relayed origin

### Headers That Claim the Requester

- `Forwarded`, `X-Forwarded-For`, `X-Forwarded-Host`, `X-Forwarded-Proto`, `X-Forwarded-Port`, `X-Forwarded-Prefix`, `X-Real-IP`, `X-Client-IP`, `True-Client-IP`, `CF-Connecting-IP`, `X-Original-URL` and `X-Rewrite-URL` are never passed on: not when forwarding upstream, relaying to another origin, storing in the queue or resending from the queue. Names are compared case-insensitively
- Pages in the WebView can set these headers freely. Dropping them keeps the upstream from trusting them as the requester's address or the original URL in access control or when building URLs
- Requests stored in the queue by 0.25.0 or earlier may still carry them; they are dropped at the time of resending
- A request carrying `X-Forwarded-Host` or `X-Forwarded-Proto` is refused with `403` by "Host Header Matching" in [2] and never reaches forwarding. For these two, the rule above matters for resending stored requests

### Accept-Encoding Header

- **Upstream**: The value sent by the WebView is not passed on; the proxy sends its own (`gzip` by default; `identity` with `enableUpstreamCompression: false` and for a request carrying `Range`). See section [7]
- **To the WebView**: A gzip body is decompressed and returned without `Content-Encoding`

### Location Header

- **rewrite**: Rewrite same-origin `301`, `302`, `303`, `307`, and `308` redirects returned to WebView to proxy URLs
- **relative resolution**: Resolve relative `Location` values against the upstream request URL
- **external notify**: Notify external-launch targets such as `tel`, `mailto`, `sms`, `geo`, `google.navigation`, and Google Maps URLs through `ProxyEventType.redirectHandled`, then return 204
- **mirror rewrite**: Rewrite a `Location` matching `mirroredOrigins` to the relay path
- **passthrough**: Pass through `Location` unchanged when it cannot be normalized to a proxy URL

## [15] Timeout/Retry Default Values

### Timeout Settings

- **connectTimeout**: 5 seconds (TCP connection establishment time limit)
- **requestTimeout**: 20 seconds (deadline for one whole request)
- **What the deadline covers**: Waiting for a free upstream connection slot, establishing the connection, receiving the headers and receiving the body all share one budget, so per-stage waits never stack up
- **Connections on deadline**: When body reception is cut short, the subscription is cancelled and the connection is destroyed, so a half-read connection does not keep occupying an upstream connection slot
- **Why the defaults are short**: In front of a WebView a person is waiting for the screen, so the defaults are shorter than they would be for background synchronization
- **Upstream-unreachable fallback**: GET/HEAD may fall back to persisted cache when the connection to the upstream fails or the request exceeds `requestTimeout`
- **Queue resends**: The same deadline applies to each resend attempt
- **Warmup**: The same deadline applies to each path fetched by `warmupCache()` (its `timeout` defaults to requestTimeout)

### Backoff Strategy

- **Interval**: Gradual extension defined by `ProxyConfig.retryBackoffSeconds` (defaults to [1, 2, 5, 10, 20, 30] seconds)
- **Retry**: Infinite retry (for network errors and for 5xx, 408, 429 and 3xx other than 303 responses). See "Retry Strategy" in [5] for `Retry-After` and the hold on 429

### Queue Processing

- **Drain Interval**: Check queue every 5 seconds and process unsent requests
- **Immediate Drain**: Draining also starts as soon as the proxy detects that connectivity is back

## [16] Cache Capacity and TTL

### Capacity Limit

- **`ProxyConfig.cacheMaxSize`**: Upper limit on the total size of the response bodies in the cache. 200 MB by default. `0` disables it; a negative value makes `start()` throw `ProxyStartException`
- **What counts**: Body sizes only (the same as `CacheStats.totalSize`). Headers and storage overhead are not counted, so the file is somewhat larger. Only the metadata (a few hundred bytes per entry) stays in memory; bodies are read one at a time when served (see "Storage Format" in [8])
- **When exceeded**: Entries are removed in the order they were stored (`createdAt`), oldest first, until the total fits within 90% of the limit. Stopping right at the limit would leave the cache pinned there, removing something on every store. The response just stored is kept
  - The order follows the time of storing rather than the last use, because recording every use would rewrite each entry, body included. Entries stored at the same time follow their keys
  - A removal raises `ProxyEventType.cacheEvicted` whose `data` holds `reason` `cacheMaxSize`, `evictedCount` (entries) and `evictedBytes` (body bytes)
  - Stores and removals run one at a time, never interleaved, so the running total stays accurate and a response just stored is never removed by a concurrent removal
- **A response whose body alone exceeds the limit**: Not stored, since it would push everything else out and then be removed itself. `ProxyEventType.cacheSkipped` is raised with `reason: cacheMaxSize`
- **When it is checked**: When a response is stored (forwarding and warmup) and in the hourly purge. Entries over the limit from a previous run are removed the next time something is stored
- **Static resources and API responses**: Not told apart; everything follows the time of storing

### Encrypting the Response Cache

While `ProxyConfig.encryptResponseCache` (default `true`) is on, the response cache (status code, headers and body) is stored in AES-256 encrypted boxes (`proxy_cache_index_secure` and `proxy_cache_body_secure`) with the same key as the cookies, the queue and the quarantine store. APIs that return personal or business data can be kept with `forceCachePaths` without leaving them on the device in the clear.

- **Not encrypted**: The box keys (the SHA-256 of the normalized URL) stay readable. Anyone who can guess a URL can tell whether it is cached
- **Cost**: Bodies are read one at a time (see "Storage Format" in [8]), so opening the cache does not decrypt every entry. Measured on a desktop CPU (AOT) with 30 KB bodies, the results were as follows

| Cache total | Open (plain) | Open (encrypted) | Memory added on open | Read of one entry when served (encrypted) | Store of one entry (plain / encrypted) |
| --- | --- | --- | --- | --- | --- |
| 29 MB | 99 ms | 92 ms | about 1 MB | 0.4 ms | 0.3 ms / 0.7 ms |
| 88 MB | 262 ms | 333 ms | about 1–6 MB | 0.4 ms | 0.2 ms / 0.8 ms |
| 199 MB | 656 ms | 749 ms | about 5–6 MB | 0.9 ms | 0.4 ms / 1.3 ms |

  - The open time is Hive reading the whole file to check its CRCs, and barely depends on encryption. With the 0.21.0 format (every entry in one box), encryption took 436 ms for 29 MB and 3,170 ms for 199 MB, and the whole cache stayed in memory
  - Measured on an Android emulator (Pixel_10_Pro_XL, 1.5 GB RAM, profile build), the results were as follows. Opening took about 9 times as long as on the desktop, about 30 ms per MB, so about 6 s for the default limit of 200 MB (estimated). This is why the cache is opened in the background after `start()` ("When the Cache Is Opened" in [8]). A real device may differ (not measured)

| Cache total | Open (plain / encrypted) | Read of one entry when served (plain / encrypted) | Store of one entry (plain / encrypted) | Writing every entry (plain / encrypted) |
| --- | --- | --- | --- | --- |
| 29 MB | about 1.1 s / about 0.9 s | 2.8 ms / 5.8 ms | 2.9 ms / 6.5 ms | 3.8 s / 6.2 s |
| 88 MB | about 2.7 s / about 2.7 s | 2.7 ms / 5.8 ms | 3.0 ms / 6.5 ms | 9.5 s / 18.2 s |

- **When switched on** (including an update from the default of 0.21.0 and earlier): An existing plain pair (`proxy_cache_index`, `proxy_cache_body`) or a `proxy_cache` of 0.21.0 and earlier is read one entry at a time into the encrypted pair, and the plain files are deleted. An entry that cannot be moved is dropped and the rest keep moving; the count is reported at the end (`ProxyEventType.errorOccurred`, `phase: cacheEncryptionMigration`, `failedCount`), since leaving no plain file behind comes first
  - The move runs when the response cache is opened in the background after `start()` ("When the Cache Is Opened" in [8]); neither `start()` nor the cookie APIs wait for it. Until it ends, requests answered from the cache and the cache APIs wait for the cache to open. On a desktop CPU with 30 KB bodies, moving a `proxy_cache` of 0.21.0 and earlier took about 1.1 s for 29 MB and 7.5 s for 199 MB. On the emulator, just writing every entry into the encrypted pair took about 18 s for 88 MB, so over 40 s is expected for 200 MB (estimated). It happens only once; when `stop()` interrupts it, the rest is moved at the next start
  - The files are deleted the ordinary way; erasing the underlying flash storage is not guaranteed. If the deletion fails, the move is retried at the next startup
- **When switched off**: The encrypted pair (and a `proxy_cache_secure` of 0.21.0) is deleted without being restored in plain form; the cache starts empty. A failed deletion does not stop startup (`ProxyEventType.errorOccurred`, `phase: cacheEncryptionCleanup`)
- **Key check**: The cache is not part of the startup check (section [4], "Decision Tables"). When the key does not match, the cache is emptied rather than failing startup, because the responses can be fetched again. The encrypted pair is deleted when the key is regenerated and when `recoverEncryptedStorage()` deletes the key (it is not listed in the result of `recoverEncryptedStorage()`)

### TTL (Time to Live) and Stale Period Management

Manage TTL and stale periods as internal state for fallback decisions while considering Cache-Control headers:

#### Calculation Logic

1. **Cache-Control: s-maxage=X**: Use X seconds as TTL (proxy-specific)
2. **Cache-Control: max-age=X**: Use X seconds as TTL
3. **Expires**: Calculate TTL as difference from Date header
4. **Default TTL**: Apply default value according to Content-Type if all above are unspecified
   - text/html: 1 hour
   - text/css, application/javascript: 24 hours
   - image/\*: 7 days
  - Others: the configured default TTL

#### Cache State Management

Cache is managed in the following 3 states and these states are used for offline or upstream-unreachable fallback decisions rather than online request suppression:

##### 1. Fresh

- **Condition**: Within TTL period
- **Behavior**: Eligible for substitute response when offline or when the upstream request times out
- **Header**: `X-Cache-Status: hit`

##### 2. Stale

- **Condition**: TTL expired, but within stale period
- **Behavior**:
  - **When Online**: Forward upstream and do not substitute from proxy cache
  - **When Offline / When Upstream Unreachable**: Eligible for substitute response from stale cache
- **Header**: `X-Cache-Status: stale`

##### 3. Expired

- **Condition**: Stale period also exceeded
- **Behavior**: Not eligible for fallback
- **Deletion**: Deleted in next purge process

#### Stale Period Setting

Set it in seconds per Content-Type with `ProxyConfig.cacheStale` (see "Configuration Example"). There is no setting that caps the stale period.

#### Special Directive Processing

- **no-cache**: May still be stored, but must not be used by the proxy to suppress online forwarding
- **no-store**: Do not persist
- **must-revalidate**: Retain as metadata on the cache entry, while keeping online behavior upstream-first

### Cache Deletion Timing

#### Automatic Deletion (Periodic Purge)

- **Execution Interval**: Every 1 hour
- **Deletion Target**:
  1. **Expired state** cache (stale period also exceeded)
  2. **Entries beyond `cacheMaxSize`** (oldest stored first; removed even in stale state)

#### Manual Deletion Methods

Provides methods for cache management. See [20] API Reference for details.

- **`clearCache()`**: Delete all cache immediately
- **`clearExpiredCache()`**: Delete only Expired state cache
- **`clearCacheForUrl(String url)`**: Delete cache for specific URL

#### Low Disk Space and Broken Entries

- **Free disk space**: Not checked. Stale entries are not removed early when space runs low; `cacheMaxSize` is the only limit on what is stored
- **An entry whose body format is unknown**: Treated as not cached (it is not deleted). It is removed as expired once its time is up
- **An entry found in only one of the two boxes**: Removed at startup ("Storage Format" in [8])

#### App Lifecycle Integration

- **App Startup**: Entries found in only one of the two boxes are removed
- **App Termination**: Nothing special is done. `stop()` closes the boxes (bodies are never held in memory in the first place)
- **Configuration Change**: The expiry already stored with an entry (computed from `cacheTtl` when it was saved) is not recalculated. The stale period is derived from the current `cacheStale` each time an entry is checked

### Cache Usage Priority

Decision order during request processing:

#### When Online

1. **Normal flow**: Forward to upstream
2. **304 response**: Pass through as part of the browser's normal cache flow
3. **Upstream unreachable (connection failure / request timeout)**: Use a fresh or stale cached entry as a substitute response, otherwise return 504
4. **HTTP 4xx**: Return the upstream response as-is
5. **HTTP 5xx**: Return the upstream response as-is

#### When Offline

1. **Fresh state**: Use as-is
2. **Stale state**: Use as-is (`X-Cache-Status: stale`)
3. **Expired/Uncached**: Fallback or 504 error

### Maintenance

- **Purge Execution**: Every hour, remove Expired cache entries and the entries beyond `cacheMaxSize`
- **State Refresh**: Periodically re-evaluate TTL / stale state of saved cache
- **Statistics**: Log cache hit rate, stale usage rate, upstream-unreachable fallback count, etc.

### Configuration Example

Settings are passed with `start(config: ProxyConfig(...))`; no configuration file (YAML or otherwise) is read. Omitting `config` uses the defaults only, and since `origin` is then empty nothing is forwarded upstream. The example below shows the cache-related settings (see `ProxyConfig` in [20] and the README for every setting).

```dart
final port = await proxy.start(
  config: const ProxyConfig(
    origin: 'https://api.example.com',
    cacheMaxSize: 200 * 1024 * 1024, // 200 MB (0 disables the limit)
    cacheTtl: {
      'text/html': 3600, // 1 hour
      'text/css': 86400, // 24 hours
      'application/javascript': 86400, // 24 hours
      'text/javascript': 86400, // 24 hours
      'image/*': 604800, // 7 days
      'default': 86400, // 24 hours
    },
    cacheStale: {
      'text/html': 86400, // 1 day
      'text/css': 604800, // 7 days
      'image/*': 2592000, // 30 days
      'default': 259200, // 3 days
    },
    forceCachePaths: ['/app/**'],
    encryptResponseCache: true,
    retryBackoffSeconds: [1, 2, 5, 10, 20, 30],
  ),
);
```

- **`cacheTtl` and `cacheStale`**: A value replaces the defaults as a whole. List every type that should keep its default, as in the example
- **Purging expired entries**: Every hour (not configurable)
- **Sending from the queue**: Every 5 seconds (not configurable)

## [17] Thread Safety

### Synchronization Control

Cache operations (put/get/purge) implement exclusive control through serialization (mutex). Guarantees data consistency even when multiple requests access cache simultaneously.

### Implementation Policy

- **Read-Write Separation**: Execute read-only operations concurrently as much as possible
- **Write Exclusion**: Completely exclusive control for write operations
- **Deadlock Avoidance**: Unify lock acquisition order to prevent deadlock

### Instances and Isolates

Using several `OfflineWebProxy` instances at the same time in one app is not supported.

- Storage initialization (stages 1 and 2 in [4]) and the recovery API are serialized across instances within one isolate
- Opening the response cache (migration included; "When the Cache Is Opened" in [8]) is serialized across instances, but under a separate exclusion from the above, since the migration can take long and must not hold up the cookie APIs. It does not overlap the recovery API, which refuses to run while any instance is running or starting (`StorageRecoveryRejection.proxyActive`); `stop()` and a failed start leave the running instances only after the opening has finished
- The queue-drain exclusion, the quarantine lock and the history lock (retention limits and migration included) belong to each instance and are not serialized across instances
- The current owner of queued requests and the hold on the queue while a sign-in is forwarded ("Owner of Queued Requests" in [5]) also belong to each instance. The cookie box, however, is shared across instances, so a sign-in through one instance changes the session of the others as well. When several instances run at once in the same isolate, the queue of another instance may therefore send requests of the previous owner with the new session, without comparing owners again (they are not protected)
- Running instances with different `encryptResponseCache` settings at the same time lets the one started later close or delete the response cache box of the other
- When the proxy is used from several isolates at once, even storage initialization and recovery are not serialized

## [18] Logging and Personal Information Protection

### Log Level

- **Default Level**: info (level suitable for production operation)
- **Debug**: Do not output confidential information even when debug is specified

### Request Log

- One line per request (time, elapsed time, method, status, path) is written with `debugPrint`. `shelf.logRequests`, used up to 0.25.0, is no longer used
- Query strings often carry search terms, one-time codes or session identifiers, so they are never logged. A request with a query gets only `?…` after its path (for example `GET     [200] /search?…`)
- A request whose handling throws gets `[ERROR <exception type>]` instead of the status. The message of the exception is not written
- To keep the fallback page's monitoring from flooding the log, `GET` / `HEAD` requests to `healthCheckPath` and `GET` requests to `statusPath` are not written (see Auto-reload of the Fallback Page in [10])
- Requests refused by Host header matching (`403`) and by path validation (`400`) are written too (see [2])

### URLs in Events

- While `ProxyConfig.includeQueryInEvents` is `false` (the default), `ProxyEvent.url` and the URL items in `data` are published without their query (from `?`) and fragment (from `#`). The items are
  - `requestReceived`: `proxyRequestUrl`, `resolvedUpstreamUrl`, `resolvedProxyUrl`
  - `redirectHandled`: `proxyRequestUrl`, `sourceUpstreamUrl`, `locationHeader`, `normalizedTargetUrl`, `resolvedUpstreamUrl`, `resolvedProxyUrl`
  - `queueResendAttempted`: `url`
- With `includeQueryInEvents: true` the full URLs are published as in 0.25.0 and earlier
- The `externalUrl` of `redirectHandled` is always the full URL, query included, whatever the setting. For an external launch (`redirectAction: launchExternal`) the proxy answers the WebView with `204` only, so this value is the only way for the app to learn what to launch (a map search term, the `?subject=` of `mailto:`, the `?q=` of `geo:` and so on). **`externalUrl` is meant to be executed by the app and contains the query, so do not write it to logs**
- The quarantine list of the admin endpoints (`enableAdminApi`, disabled by default) returns full URLs so that requests can be told apart
- Forwarding to the upstream, the `Location` returned to WebView and the Dart API `recentResendResults` are not affected. The `recentResendResults` of the status endpoint always drops the query ("Status Endpoint" in [5])
- When a cookie is not saved, `errorOccurred` (`operation: cookieSave`) carries, for a cookie breaking the acceptance rules, the reason for the rejection in `reason` ("Acceptance Rules for Upstream Set-Cookie" in [4]) and the cookie name in `cookieName`; for a queue response that is not saved, `cookieJarReset`, `signInInProgress` or `queueOwnerChanged` in `reason` ("Set-Cookie in Queue Responses" in [5]) and `cookieName`; for any other failure, the type of the exception in `error` and `invalidSetCookie` (the `Set-Cookie` could not be parsed) or `storageFailure` (including an unavailable storage) in `reason`. The `Set-Cookie` value (a session identifier, for example) is never included
- For `errorOccurred` raised when path validation refuses a request (`phase: requestPath`), `ProxyEvent.url` also drops the query and fragment under the rule above
- `cacheSkipped` (`reason: userScoped`, `ownerChanged`) and `cacheMiss` (`reason: ownerMismatch`) for user-scoped responses carry only `reason` in `data`, never the owner's HMAC, cookies or the value of `Authorization`
- When a response cannot be stored in the cache, `errorOccurred` (`phase: cacheResponse`) likewise carries only the type of the exception in `error` and `storageFailure` in `reason`, never the message of the exception
- When a request is not stored because of the queue limits, `errorOccurred` (`phase: queueLimit`) carries `ProxyEvent.url` without the query and fragment under the rule above, and only `phase` and `limit` in `data`. The headers and body of the request are not included. Likewise, when a request is not stored because of the storage or the lock (`phase: queueSave`), `data` carries only `phase` and `reason`

### Masking Targets

- The request log never contains headers (`Authorization`, `Cookie`, `Set-Cookie` and so on) or bodies
- `getQueuedRequests()` replaces the values of headers that may carry secrets (`Cookie`, `Authorization`, and names containing `token`, `session` and so on) with `***` (`QueuedRequest` in [20]). The query of the URL is not masked

### Log Output Example

```
2026-10-21T16:43:52.727866  0:00:00.005345 GET     [200] /search?…
2026-10-21T16:43:53.044744  0:00:00.007235 POST    [202] /api/sales.json
2026-10-21T16:43:53.144145  0:00:00.001021 GET     [ERROR StateError] /page
```

## [19] Platform-Specific Notes

### iOS (App Transport Security)

- **ATS Exception**: Configuration required to allow HTTP connection to 127.0.0.1
- **Info.plist Configuration**:

```xml
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
</dict>
```

### Android (Network Security Config)

- **cleartext Exception**: Allow HTTP connection to 127.0.0.1
- **network_security_config.xml Configuration**:

```xml
<network-security-config>
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
    </domain-config>
</network-security-config>
```

### Android Auto Backup

- **Scope**: Android Auto Backup may include Hive's storage directory and the secure storage data (not verified on a device)
- **After restore**: On a device restored from such a backup, the key for the restored encrypted boxes may be unreadable (`keyUnreadable`) or missing (`keyMissing`) (neither verified on a device). When a queue, quarantine or dropped-history box has content, startup fails and the recovery API applies (see [4])
- **Recommendation**: Exclude Hive's storage directory and the secure storage data from backup in the app

### Recommendations

- **Use IP Address**: Recommend using `127.0.0.1` over `localhost`
- **Reason**: Name resolution of localhost may be unstable depending on platform

## [20] API Reference

### Basic Operations

#### `Future<int> start({ProxyConfig? config})`

Starts the proxy server.

- **Parameters**:
  - `config`: Configuration object (when omitted, the defaults only; `origin` is then empty, so nothing is forwarded upstream. No configuration file is read)
- **Return Value**: Actually used port number
- **Exceptions**:
  - `ProxyStartException`: When server startup fails, including when the server is already running or still starting, when a retention limit is negative, when `quarantineResponseBodyMaxBytes` is outside 0 to 65536, when `maxRequestBodyBytes`, `queueMaxCount` or `queueMaxBytes` is out of range, when `queueOwnerResolver` is set while `authResumePaths` is empty, when `forwardWebViewCookieNames` is invalid, when `host` is not loopback (`127.0.0.0/8`, `::1` or `localhost`), or when `addCorsHeaders` is `true` with an empty `corsAllowedOrigins`, `corsAllowedOrigins` holds a value that is not an origin, or `'*'` is mixed with other values (see "CORS Headers" in [2])
  - `StorageIntegrityException`: When the encrypted storage cannot be used (see the decision tables in [4]). A subclass of `ProxyStartException`, thrown without wrapping. Nothing has been deleted
  - `PortBindException`: When port binding fails
- **Storage**: After storage initialization, the retention limits of the quarantine store and the dropped history are checked (see [5])
- **Response cache**: Returns without waiting for it to open; it is opened in the background ("When the Cache Is Opened" in [8], `cacheReady`)

```dart
final proxy = OfflineWebProxy();
final port = await proxy.start();
print('Proxy started on port: $port');
```

#### `Future<void> stop()`

Stops the proxy server.

- **Return Value**: None
- **Exceptions**:
  - `ProxyStopException`: When server stop fails, including when the exclusion with rebind recovery (such as `ensureRunning()`) cannot be acquired within the time limit (30 seconds; `cause` is the `TimeoutException`, and the server is not stopped)
- **Queue draining**: A drain in progress exits instead of moving on to the next item. A deferred migration that has not started copying is cancelled; one that is copying is awaited
- **Item being saved**: The save of a queued item whose send has finished is awaited before the boxes are closed. An item that tries to start saving after closing has begun stays queued and is resent at the next startup
- **Response cache**: If it is still opening, the migration is interrupted and the opening is awaited before the cache is closed. The rest is moved at the next start. Responses held while the cache was opening are dropped without being stored; storing under way is awaited before the cache is closed

```dart
await proxy.stop();
```

#### `Future<void> get cacheReady`

Returns a `Future` that completes once the response cache is open and the responses held while it was opening are stored ("When the Cache Is Opened" in [8]).

- **Return Value**: A `Future` that completes once the cache is open and the held responses are stored. It completes at once when the proxy is not running, and also completes without throwing when the cache cannot be opened (reported with `ProxyEventType.errorOccurred`, `phase: cacheOpen`)
- **Note**: Until the cache is open, responses to online GETs are returned without waiting and stored in the background once it is open (up to 16 MiB of bodies are held), and requests answered from the cache wait for up to `requestTimeout`. Read it after `start()` has completed (read earlier, it may complete at once)

```dart
await proxy.start(config: config);
// Wait for the cache before showing a screen offline right after startup
await proxy.cacheReady;
```

#### `bool get isRunning`

Gets the operational state of the proxy server.

- **Return Value**: `true` if server is running

### Connection Recovery

#### `int? get port`

Returns the currently bound port number.

- **Return Value**: Port number while running, `null` when not started

#### `Uri? get baseUri`

Returns the proxy base URI that the WebView loads.

- **Return Value**: URI in `http://<host>:<port>` form, `null` when not started

#### `String? get accessToken`

Returns the secret that limits access to the proxy to the WebView (section [2], Restricting Access).

- **Return Value**: The secret while running (set before `start()` begins listening). `null` while stopped and after a failed start
- **Generation**: Generated on every `start()` and kept across a rebind by automatic recovery. Never returned over HTTP
- **Related constants**: `OfflineWebProxy.accessTokenCookieName` (`'__offline_web_proxy_token'`), `OfflineWebProxy.accessTokenHeaderName` (`'X-Offline-Web-Proxy-Token'`)

#### `Future<bool> probe({Duration timeout = const Duration(seconds: 2)})`

Sends a request to the health check path to verify that the proxy actually responds.

- **Parameters**:
  - `timeout`: Maximum time to wait for a response (default 2 seconds)
- **Return Value**: `true` when `204` is received, `false` on connection failure, timeout, or unexpected status

```dart
if (!await proxy.probe()) {
  await proxy.ensureRunning();
}
```

#### `Future<ProxyRecoveryResult> ensureRunning({Duration probeTimeout = const Duration(seconds: 2), bool force = false, Duration? downtime})`

Verifies responsiveness and rebinds the server only when it does not respond.

- **Parameters**:
  - `probeTimeout`: Timeout for the responsiveness check
  - `force`: When `true`, rebinds regardless of the check result
  - `downtime`: Estimated downtime, recorded as `downtimeMs` in events and diagnostics
- **Return Value**: Recovery result (`ProxyRecoveryResult`)
- **Exceptions**: None. Failure details are carried in `cause` and `error` of the result

```dart
final result = await proxy.ensureRunning();
if (result.restarted && result.reloadUri != null) {
  await controller.loadRequest(result.reloadUri!);
}
```

#### `Future<ProxyRecoveryResult> recoverFromWebResourceError({int? errorCode, String? failingUrl, bool isMainFrame = true})`

Attempts recovery triggered by a resource error reported by the WebView.

- **Parameters**:
  - `errorCode`: Error code reported by the WebView (recorded as diagnostics)
  - `failingUrl`: URL that failed
  - `isMainFrame`: Whether the failure occurred in the main frame
- **Return Value**: Recovery result. For URLs unrelated to the proxy, `cause` is `unrelated` and no rebind is performed
- **Note**: No end-user message is returned. Presentation is the responsibility of the host app

#### `Uri? resolveReloadUri(String lastUrl)`

Rewrites a URL held by the WebView into one loadable on the current port.

- **Parameters**:
  - `lastUrl`: URL held by the WebView
- **Return Value**: Rewritten URI, or `null` when the URL is out of scope

#### `Future<ProxyDiagnostics> getDiagnostics()`

Returns diagnostics about health monitoring and recovery.

- **Return Value**: Diagnostics (`ProxyDiagnostics`)
- **Purpose**: Root cause analysis and logging when a failure occurs
- **Cookie storage**: `lastCookieStorageDiscardedAt` and `lastCookieStorageDiscardReason` show when and why this instance discarded the cookie box (see [4])

#### `ProxyLifecycleGuard`

Observer that verifies responsiveness and recovers in step with the app lifecycle.

- **Constructor Arguments**:
  - `proxy`: `OfflineWebProxy` instance to watch
  - `onRecovered`: Callback invoked when a rebind happened
  - `onFailed`: Callback invoked when recovery was not possible (optional)
  - `currentUrlProvider`: Function returning the currently displayed URL (optional). Used to compute `reloadUri`
- **Relation to the fallback page**: The offline fallback page generated by the proxy reloads itself by reading the status endpoint. The 504 page reloads only when it was reached by an automatic reload (`enableAutoReloadContinuation`) or when `enableGatewayTimeoutAutoReload` is on (see Auto-reload of the Fallback Page in [10]). `ProxyLifecycleGuard` covers recovery when the proxy socket itself stops responding

```dart
final guard = ProxyLifecycleGuard(
  proxy: proxy,
  currentUrlProvider: () => currentPageUrl,
  onRecovered: (result) {
    final reloadUri = result.reloadUri;
    if (reloadUri != null) {
      controller.loadRequest(reloadUri);
    } else {
      controller.reload();
    }
  },
);
WidgetsBinding.instance.addObserver(guard);
```

### Cache Management

#### `Future<void> clearCache()`

Deletes all cache immediately.

- **Return Value**: None
- **Exceptions**:
  - `CacheOperationException`: When cache deletion fails

```dart
await proxy.clearCache();
```

#### `Future<void> clearWebStorageSnapshot()`

Deletes the web storage snapshot saved through `enableWebStorageInheritance` (see "Web Storage Bridge" in [5]). Call it before the user signs out or hands the device over. It can be called whether or not the proxy is running, whatever the setting.

- **Return Value**: None
- **Exceptions**:
  - `CacheOperationException`: When the deletion fails (`operation` is `clearWebStorageSnapshot`)
- **Notes**:
  - While the encrypted box is open (running with the bridge on), its records are removed and the box is compacted. Otherwise the files of the encrypted box (`proxy_web_storage_secure`) and of the plain box of 0.25.0 and earlier (`proxy_web_storage`) are deleted. A box another instance in the isolate has open is emptied and compacted without being closed
  - Called before the first start, it initializes Hive and opens the port preference box to find the storage directory
  - Erasure from flash storage is not guaranteed. The key and the other storage are left alone

```dart
await proxy.clearWebStorageSnapshot();
```

#### `Future<void> clearExpiredCache()`

Deletes only Expired state cache.

- **Return Value**: None
- **Exceptions**:
  - `CacheOperationException`: When cache deletion fails

```dart
await proxy.clearExpiredCache();
```

#### `Future<void> clearCacheForUrl(String url)`

Deletes cache for a specific URL.

- **Parameters**:
  - `url`: URL to delete (normalized then hashed)
- **Return Value**: None
- **Exceptions**:
  - `ArgumentError`: When invalid URL is specified
  - `CacheOperationException`: When cache deletion fails

```dart
await proxy.clearCacheForUrl('https://example.com/api/data');
```

#### `Future<List<CacheEntry>> getCacheList({int? limit, int? offset})`

Gets list of cache entries.

- **Parameters**:
  - `limit`: Upper limit of items to retrieve (no limit when omitted; every entry from `offset` on is returned)
  - `offset`: Starting position for retrieval (0 when omitted)
- **Return Value**: List of cache entries
- **Exceptions**:
  - `CacheOperationException`: When cache retrieval fails

```dart
final cacheList = await proxy.getCacheList(limit: 50);
for (final entry in cacheList) {
  print('URL: ${entry.url}, Status: ${entry.status}');
}
```

#### `Future<CacheStats> getCacheStats()`

Gets cache statistics.

- **Return Value**: Cache statistics
- **Exceptions**:
  - `CacheOperationException`: When statistics retrieval fails

```dart
final stats = await proxy.getCacheStats();
print('Cache size: ${stats.totalSize} bytes');
```

#### `Future<WarmupResult> warmupCache({List<String>? paths, int? timeout, int? maxConcurrency, bool followReferences = false, WarmupProgressCallback? onProgress, WarmupErrorCallback? onError})`

Pre-fetch fallback cache for the specified path list.

- **Invocation**: `start()` never calls it. Setting `ProxyConfig.startupPaths` does not pre-fetch anything at startup. Call it when the app is ready, for example after sign-in, so that resources requiring authentication can be fetched too
- **Parameters**:
  - `paths`: Path list to pre-fetch (uses `ProxyConfig.startupPaths` when omitted)
  - `timeout`: Timeout seconds for each path (uses configuration value when omitted)
  - `maxConcurrency`: Number of concurrent executions (uses configuration value when omitted)
  - `followReferences`: Also fetch the resources referenced by the warmed HTML and CSS (default `false`). Same-origin resources and those on an origin listed in `mirroredOrigins` are covered
  - `onProgress`: Progress callback function
  - `onError`: Error callback function
- **Return Value**: Detailed information of pre-fetch results
- **Exceptions**:
  - `ArgumentError`: When invalid path is included
  - `WarmupException`: When the entire pre-fetch process fails
- **Interaction with upstream reachability**: While the circuit breaker is open (or the link layer is down), no request is sent and every path is reported as a failure. The outcome of each fetch feeds the reachability decision
- **Cookies**: The cookie jar is sent, exactly as on the forwarding path, so a resource that requires authentication can be warmed up

```dart
// Pre-fetch with configured path list
final result = await proxy.warmupCache();

// Pre-fetch with custom path list
final result = await proxy.warmupCache(
  paths: [
    '/config',
    '/user/profile',
  ],
  timeout: 10,
  maxConcurrency: 2,
  onProgress: (completed, total) {
    print('Progress: $completed/$total');
  },
  onError: (path, error) {
    print('Failed to update $path: $error');
  },
);

print('Success: ${result.successCount}, Failed: ${result.failureCount}');
```

### Cookie Management

Cookie APIs wait for stage 1 of storage initialization (see [4]), even before startup or after `stop()`. When the encrypted storage cannot be used, the `CookieOperationException` they throw carries a `StorageIntegrityException` as its `cause`. The failure is not kept; the next call or `start()` checks again.

#### `Future<List<CookieInfo>> getCookies({String? domain})`

Gets list of currently stored cookies.

- **Parameters**:
  - `domain`: Domain to filter (all domains when omitted)
- **Return Value**: List of cookie information (values masked for security)
- **Exceptions**:
  - `CookieOperationException`: When cookie retrieval fails

```dart
final cookies = await proxy.getCookies(domain: 'example.com');
for (final cookie in cookies) {
  print('Name: ${cookie.name}, Domain: ${cookie.domain}');
}
```

#### `Future<void> restoreCookies(Iterable<CookieRestoreEntry> entries, {String? queueOwnerId})`

Restores cookies obtained outside the proxy, such as from native implementations. This method can be called before proxy startup, and restored cookies are used for upstream requests after startup.

- **Parameters**:
  - `entries`: List of cookies to restore
  - `queueOwnerId`: The user of the restored session, in the same form as `queueOwnerResolver` returns. Used only when the proxy was started with `queueOwnerResolver`; it then becomes the current owner of queued requests. Without it, the queue pauses with `ownerUnresolved` ("Changing the Session Outside a Sign-in" in [5]). Not used without `queueOwnerResolver` or before the first start
- **Return Value**: None
- **Exceptions**:
  - `CookieOperationException`: When cookie restoration fails

`CookieRestoreEntry` provides both a structured constructor and a factory that parses a `Set-Cookie` string.

The cookies passed are treated as values from the app, and the acceptance rules applied to upstream responses ("Acceptance Rules for Upstream Set-Cookie" in [4]) are not applied. `CookieRestoreEntry.fromSetCookieHeader()` also takes `Domain` and `Secure` as they are without checking them against `requestUrl`. `Expires`, `Max-Age` and `Path` are parsed, and the expiry is capped at 400 days, the same way as in "Cookie Evaluation Criteria" in [4] (an expiry passed to the structured constructor is not capped).

```dart
await proxy.restoreCookies([
  CookieRestoreEntry.fromSetCookieHeader(
    setCookieHeader: 'SESSION=abc123; Path=/; Secure; HttpOnly',
    requestUrl: 'https://api.example.com/login',
  ),
]);
```

#### `Future<String?> getCookieHeaderForUrl(String url)`

Gets the Cookie header value that should be sent to the specified absolute URL.

This API only accepts URLs that are in the same origin as the `origin` configured at `start()`.

- **Parameters**:
  - `url`: Absolute target URL
- **Return Value**: `Cookie` header value, or `null` when no cookies match
- **Exceptions**:
  - `ArgumentError`: When the URL is invalid or outside the configured origin
  - `CookieOperationException`: When header generation fails

```dart
final cookieHeader =
    await proxy.getCookieHeaderForUrl('https://api.example.com/app/api');
if (cookieHeader != null) {
  print('Cookie: $cookieHeader');
}
```

#### `Uri? tryResolveUpstreamUrl(String url)`

Resolves a proxy URL or a URL in the configured `origin` to the canonical upstream URL that can be used for external delegation decisions.

- **Parameters**:
  - `url`: Absolute URL to resolve
- **Return Value**: Resolved upstream URL, or `null` when it cannot be resolved
- **Notes**:
  - Returns `null` for proxy static-resource URLs
  - Treats `localhost` and `127.0.0.1` as the same loopback alias only when identifying proxy URLs
  - Returns `null` for same-origin URLs that cannot be mapped back into the proxy path when `origin` has a base path

```dart
final upstreamUrl = proxy.tryResolveUpstreamUrl(
  'http://127.0.0.1:$proxyPort/app/map?mode=car',
);
```

#### `ProxyNavigationResolution resolveNavigationTarget({required String targetUrl, String? sourceUrl})`

Resolves a navigation target before WebView navigation and returns the upstream URL, proxy URL, and delegation metadata together.

- **Parameters**:
  - `targetUrl`: Candidate navigation target URL
  - `sourceUrl`: Base URL used to resolve relative, scheme-relative, query-only, and fragment-only targets
- **Return Value**: `ProxyNavigationResolution`
- **Notes**:
  - `disposition` returns `inWebView`, `localOnly`, `external`, `unresolved`, or `invalid`
  - `reason` returns the classification reason such as `proxyUrl`, `configuredOriginUrl`, `staticResource`, or `outsideProxyScope`
  - Non-HTTP(S) schemes return `external`
  - Relative targets without `sourceUrl` return `unresolved`
  - Same-origin URLs outside the proxy-mappable base path return `unresolved`

```dart
final resolution = proxy.resolveNavigationTarget(
  targetUrl: '../map?mode=car',
  sourceUrl: 'http://127.0.0.1:$proxyPort/app/orders/detail',
);

if (resolution.disposition == ProxyNavigationDisposition.inWebView) {
  print('Upstream: ${resolution.upstreamUri}');
  print('Proxy: ${resolution.proxyUri}');
}
```

#### `ProxyWebViewNavigationRecommendation recommendMainFrameNavigation({required String targetUrl, String? sourceUrl})`

Returns a recommended WebView main-frame delegate action: `allow`, `cancel`, `loadProxyUrl`, or `launchExternal`.

- **Parameters**:
  - `targetUrl`: Candidate navigation target URL
  - `sourceUrl`: Base URL used to resolve relative, scheme-relative, query-only, and fragment-only targets
- **Return Value**: `ProxyWebViewNavigationRecommendation`
- **Notes**:
  - `launchExternal` populates `externalUri` with a normalized URL that can be passed directly to an external launcher
  - `loadProxyUrl` populates `webViewUri` with the proxy URL to load explicitly
  - `cancel` is not limited to dangerous URLs; it also covers cases such as `outsideProxyScope` or `relativeUrlWithoutSource`, where this library cannot make a safe decision by itself
  - Upstream redirect `Location` values are handled inside the proxy with the same resolution rules

```dart
final recommendation = proxy.recommendMainFrameNavigation(
  targetUrl: 'https://example.com/base/app/map?mode=car',
  sourceUrl: 'http://127.0.0.1:8080/app/orders/detail',
);

switch (recommendation.action) {
  case ProxyWebViewNavigationAction.allow:
    break;
  case ProxyWebViewNavigationAction.loadProxyUrl:
    await controller.loadRequest(recommendation.webViewUri!);
    break;
  case ProxyWebViewNavigationAction.launchExternal:
    print(recommendation.externalUri);
    break;
  case ProxyWebViewNavigationAction.cancel:
    print(recommendation.resolution.reason);
    break;
}
```

#### `ProxyWebViewNavigationRecommendation recommendNewWindowNavigation({required String targetUrl, String? sourceUrl})`

Returns a recommended WebView new-window delegate action: `cancel`, `loadProxyUrl`, or `launchExternal`.

- **Parameters**:
  - `targetUrl`: Candidate navigation target URL
  - `sourceUrl`: Base URL used to resolve relative, scheme-relative, query-only, and fragment-only targets
- **Return Value**: `ProxyWebViewNavigationRecommendation`
- **Notes**:
  - Uses the same URL resolution rules as the main-frame API
  - Never returns `allow` for a new window

#### `Future<void> clearCookies({String? domain})`

Deletes cookies.

- **Parameters**:
  - `domain`: Domain to delete (deletes all cookies when omitted)
- **Return Value**: None
- **Exceptions**:
  - `CookieOperationException`: When cookie deletion fails
- **Note**: Deletes from both file and memory cache simultaneously. With `queueOwnerResolver` set when the proxy was started, removing every cookie or a domain sent to the host of the configured `origin` pauses the queue with `ownerUnresolved` ("Changing the Session Outside a Sign-in" in [5])

```dart
await proxy.clearCookies(); // Delete all cookies (file + memory)
await proxy.clearCookies(domain: 'example.com'); // Delete only specific domain
```

### Queue Management

#### `Future<List<QueuedRequest>> getQueuedRequests()`

Gets list of requests currently stored in queue.

- **Return Value**: List of queued requests, ordered by `queuedAt`, oldest first (see "Order of Lists and Limit-Based Removal" in [5])
- **Exceptions**:
  - `QueueOperationException`: When queue retrieval fails
- **Waiting for migration**: Items still in a legacy plain box are included with `pendingMigration` set to `true`
- **Header masking**: The value of any header that may carry secrets is replaced with `***`. Names are compared lower-cased, with `_` read as `-`
  - Masked on an exact name: `cookie`, `authorization`, `proxy-authorization`
  - Masked on a name fragment: `auth`, `token`, `secret`, `session`, `csrf`, `xsrf`, `key`, `pass`, `credential`, `signature`, `jwt`, `cookie`
  - Never masked: the header named by `ProxyConfig.idempotencyHeaderName`
  - Only the headers the client sent are stored; the headers the proxy adds are attached when sending
  - The query of the URL is not masked. Resends use the stored values

```dart
final queued = await proxy.getQueuedRequests();
print('Queued requests: ${queued.length}');
```

#### `List<QueueResendResult> get recentResendResults`

Gets the recent resend outcomes. A queued request is resent in the background, so its response never reaches the page that made it; read these when the app has to reconcile what the upstream recorded.

- **Return Value**: Outcomes with the newest last (up to 20)
- **Exceptions**: None
- **Note**: The body is never included. They are held in memory for monitoring only and are lost when the app process ends

```dart
for (final result in proxy.recentResendResults) {
  print('${result.method} ${result.url} -> ${result.statusCode}');
}
```

#### `Future<List<DroppedRequest>> getDroppedRequests({int? limit})`

Gets history of dropped requests.

- **Parameters**:
  - `limit`: Upper limit of items to retrieve (every item when omitted, an empty list when 0 or less). Counted from the head after sorting
- **Return Value**: List of dropped requests, ordered by `droppedAt`, oldest first
- **Waiting for migration**: Entries still in a legacy plain box are included with `pendingMigration` set to `true`
- **Exceptions**:
  - `QueueOperationException`: When history retrieval fails

```dart
final dropped = await proxy.getDroppedRequests();
for (final request in dropped) {
  print('URL: ${request.url}, Reason: ${request.dropReason}');
}
```

#### `Future<void> clearDroppedRequests()`

Clears history of dropped requests.

- **Return Value**: None
- **Exceptions**:
  - `QueueOperationException`: When history deletion fails, including when the history lock cannot be acquired within 30 seconds
- **Note**: Also clears the entries waiting in a legacy plain box

```dart
await proxy.clearDroppedRequests();
```

#### `Future<int> acknowledgeDroppedRequests()`

Marks the dropped request history as reviewed.

- **Return Value**: Number of entries changed to acknowledged
- **Exceptions**:
  - `QueueOperationException`: When the update fails, including when the history lock cannot be acquired within 30 seconds
- **Usage**: Detect unreviewed entries at startup with `ProxyStats.unacknowledgedDroppedCount`, then call this once they have been shown to the operator. The history itself is kept, so the content stays available afterwards
- **Note**: Also acknowledges the entries waiting in a legacy plain box, so they do not turn unacknowledged after migration

```dart
final stats = await proxy.getStats();
if (stats.unacknowledgedDroppedCount > 0) {
  // Show the requests that were lost before marking them as reviewed
  await proxy.acknowledgeDroppedRequests();
}
```

#### `Future<List<RequestStatus>> getRequestStatuses(List<String> idempotencyKeys)`

Returns where each update request stands, looked up by its idempotency key. The decision is the same as the status endpoint lookup (section [5], "Looking Up a Request's State").

- **Parameters**:
  - `idempotencyKeys`: Keys to look up. Matched with surrounding whitespace removed; empty keys are ignored. No limit on count or length
- **Returns**: A list of `RequestStatus` in the order given (empty keys left out)
- **Exceptions**:
  - `QueueOperationException`: When a store is not open or cannot be read. `RequestState.unknown` is never returned in that case, because the proxy cannot tell whether the request is gone
- **Note**: Read-only; the queue and the quarantine store are never changed

```dart
final statuses = await proxy.getRequestStatuses([requestId]);
if (statuses.single.state == RequestState.quarantined) {
  // Tell the operator the upstream rejected it and ask for it again
}
```

### Quarantine Management

When `ProxyConfig.dropPolicy` is `DropPolicy.quarantine` (the default), a request rejected by the upstream is moved to a quarantine store with its body intact. The following APIs let an operator inspect it and choose between resending and discarding.

#### `Future<List<QuarantinedRequest>> getQuarantinedRequests({int? limit})`

Gets the list of quarantined requests.

- **Parameters**:
  - `limit`: Upper limit of items to retrieve (every item when omitted, an empty list when 0 or less). Counted from the head after sorting
- **Return Value**: List of quarantined requests, ordered by `quarantinedAt`, oldest first
- **Waiting for migration**: Items still in a legacy plain box are included with `pendingMigration` set to `true`
- **Exceptions**:
  - `QueueOperationException`: When retrieval fails
- **Note**: The body is not returned. Use `retryQuarantinedRequest()` to resend it. With `quarantineResponseBodyMaxBytes` set, the start of the refusing response body is returned as `responseBodyPreview`; this is the only API that returns it

```dart
final quarantined = await proxy.getQuarantinedRequests();
for (final request in quarantined) {
  print('${request.method} ${request.url} -> ${request.statusCode}');
}
```

#### `Future<void> resumeQueue()`

Resumes sending from a queue paused by `authRequiredStatusCodes` ("Pausing on an Authentication-Required Answer" in [5]). It also resumes a queue paused because the owner could not be determined (`ownerUnresolved`; "Owner of Queued Requests" in [5]).

- **Return Value**: None
- **Note**: Sending starts from the request that caused the pause. After resuming from `ownerUnresolved`, requests of a known owner are removed as `owner_changed` without being sent, because a different owner is taken to have signed in. It can be called when the queue is not paused; then a request already being sent before the call does not pause the queue even when answered with a listed code. Does nothing while the proxy is stopped. It does not end the hold after a 429 (`rateLimited`), which ends on its own at `queuePausedUntil`

```dart
// Call after the user signs in again
await proxy.resumeQueue();
```

#### `Future<bool> skipPausedRequest()`

Removes the request that paused the queue and resumes sending, so that a request that keeps getting the same answer after signing in again does not stop the queue for good.

- **Return Value**: `true` when removed. `false` when the queue is not paused, when the proxy is stopped, or when the request is no longer in the queue (in the last case the pause still ends)
- **Exceptions**:
  - `QueueOperationException`: When the request cannot be written to the quarantine store or the dropped history, or when the queue, quarantine or dropped-history lock cannot be acquired within 30 seconds. The request stays in the queue and the queue stays paused
- **Note**: The request goes to the quarantine store or the dropped history according to `dropPolicy`, with reason `authentication_required`. With `quarantine`, a request that alone exceeds `quarantineMaxBytes` is recorded in the dropped history as `quarantine_too_large`. The hold after a 429 (`rateLimited`) and the pause for an undetermined owner (`ownerUnresolved`) are not covered, and `false` is returned

```dart
if ((await proxy.getStats()).queuePausedReason ==
    QueuePauseReason.authenticationRequired) {
  await proxy.skipPausedRequest();
}
```

#### `Future<bool> retryQuarantinedRequest(String id)`

Moves a quarantined request back to the queue and resends it.

- **Parameters**:
  - `id`: Identifier returned by `getQuarantinedRequests()`
- **Return Value**: `true` when moved back to the queue, `false` when no entry matches or the entry is waiting for migration from a legacy plain box
- **Exceptions**:
  - `QueueOperationException`: When the operation fails, including when the quarantine lock cannot be acquired within 30 seconds
- **Note**: The retry count is reset. Call it after the cause of the rejection has been fixed. The owner (`queueOwnerResolver`) is kept, so put a request quarantined as `owner_changed` back after its owner signs in again. The kept start of the response body (`responseBodyPreview`) is removed

```dart
// Resend after the upstream side has been corrected
await proxy.retryQuarantinedRequest(quarantined.first.id);
```

#### `Future<bool> discardQuarantinedRequest(String id)`

Discards a quarantined request.

- **Parameters**:
  - `id`: Identifier returned by `getQuarantinedRequests()`
- **Return Value**: `true` when discarded, `false` when no entry matches or the entry is waiting for migration from a legacy plain box
- **Exceptions**:
  - `QueueOperationException`: When the operation fails, including when the quarantine lock cannot be acquired within 30 seconds

```dart
await proxy.discardQuarantinedRequest(quarantined.first.id);
```

#### `Future<void> clearQuarantinedRequests()`

Discards every quarantined request.

- **Return Value**: None
- **Exceptions**:
  - `QueueOperationException`: When deletion fails, including when the quarantine lock cannot be acquired within 30 seconds
- **Note**: Also discards the requests waiting in a legacy plain box

```dart
await proxy.clearQuarantinedRequests();
```

### Encrypted Storage Recovery

#### `Future<EncryptedStorageRecoveryResult> recoverEncryptedStorage()`

Call it when `start()` or a cookie API fails with `StorageIntegrityException` and retries do not help, after explaining to the user what will be lost and obtaining consent. See "Recovery API" in [4] for the decisions and handling.

- **Return Value**: `EncryptedStorageRecoveryResult`: whether anything was done, why not, which boxes were deleted, rebuilt or kept, and whether the key was deleted
- **Exceptions**:
  - `StorageRecoveryException`: When deleting a box file or the key fails, for example. Running the recovery again is safe
- **Notes**:
  - While a proxy in the isolate is running or starting, nothing is done and `proxyActive` is returned
  - Rebuilding a box damaged at its head loses the records at its head, and how many is unknown (`rebuiltBoxes`)
  - A box whose check exceeded the time limit is checked again after the boxes are closed, with a limit of 2 minutes per box, and handled by that result (beyond 2 minutes nothing is done and `verificationTimedOut` is returned): deleted when it does not match the key (`deletedBoxes`), rebuilt when it is damaged at its head (`rebuiltBoxes`). When its first record is only partly written and no record matches the key, it is truncated to 0 bytes, losing nothing (`rebuiltBoxes`)
  - Deleting the key also removes cookies, and with them the sign-in state. The encrypted response cache (`encryptResponseCache`) and the web storage snapshot are deleted too (not listed in the result)
  - After startup fails with `StorageIntegrityException`, `getStats()` returns zero, so do not base a confirmation screen on it

```dart
// Example for when StorageIntegrityException persists after retrying start()
try {
  await proxy.start(config: config);
} on StorageIntegrityException catch (error) {
  if (error.failure == StorageIntegrityFailure.temporarilyUnavailable ||
      error.failure == StorageIntegrityFailure.keyWriteFailed) {
    // The recovery API cannot fix these. Retry start() later.
    rethrow;
  }

  // Recover only after explaining what will be lost and obtaining consent.
  // askUserToConfirm is a placeholder for a function the app provides.
  if (!await askUserToConfirm(error.failure)) {
    rethrow;
  }
  final result = await proxy.recoverEncryptedStorage();
  if (!result.performed &&
      result.rejection != StorageRecoveryRejection.startWillSucceed) {
    // temporarilyUnavailable / proxyActive / verificationTimedOut: retry later
    rethrow;
  }
  await proxy.start(config: config);
}
```

### Statistics and Monitoring

#### `Future<ProxyStats> getStats()`

Gets proxy server statistics.

- **Return Value**: Proxy statistics
- **Exceptions**:
  - `StatsOperationException`: When statistics retrieval fails
- **Counts**: The queue, quarantine and dropped-history counts include entries waiting in a legacy plain box. They are zero when startup failed before the storage was opened (for example with `StorageIntegrityException`) and after `stop()`

```dart
final stats = await proxy.getStats();
print('Total requests: ${stats.totalRequests}');
print('Cache hit rate: ${stats.cacheHitRate}%');
print('Queue length: ${stats.queueLength}');
```

#### `Stream<ProxyEvent> get events`

Gets event stream of proxy server.

- **Return Value**: Stream of proxy events
- **Use**: Real-time monitoring, log output

```dart
proxy.events.listen((event) {
  switch (event.type) {
    case ProxyEventType.cacheHit:
      print('Cache hit: ${event.url}');
      break;
    case ProxyEventType.requestQueued:
      print('Request queued: ${event.url}');
      break;
  }
});
```

### Data Class Definitions

#### `CacheEntry`

Class representing cache entry information.

```dart
class CacheEntry {
  final String url; // Original URL of cached resource
  final int statusCode; // HTTP status code (200, 404, etc.)
  final String contentType; // Value of Content-Type header
  final DateTime createdAt; // Cache creation date/time
  final DateTime expiresAt; // Cache expiration time
  final CacheStatus status; // Cache state (fresh, stale, expired)
  final int sizeBytes; // Size of cache file (bytes)
}

enum CacheStatus {
  fresh, // Within TTL period and usable
  stale, // TTL expired but within Stale period
  expired // Stale period also exceeded, target for deletion
}
```

#### `CookieInfo`

Class representing stored cookie information (values masked for security).

```dart
class CookieInfo {
  final String name; // Cookie name
  final String value; // Cookie value (masked with "***" for security)
  final String domain; // Valid domain
  final String path; // Valid path
  final DateTime? expires; // Expiration time (null=session cookie)
  final bool secure; // Presence of Secure attribute
  final String? sameSite; // SameSite attribute ("Strict", "Lax", "None")
}
```

#### `QueuedRequest`

Class representing information of requests queued when offline.

```dart
class QueuedRequest {
  final String url; // Request URL
  final String method; // HTTP method (POST, PUT, DELETE, etc.)
  final Map<String, String> headers; // Request headers (sensitive info already masked)
  final DateTime queuedAt; // Queuing date/time (updated by a quarantine retry)
  final DateTime acceptedAt; // First accepted (never changes across a retry)
  final int retryCount; // Current retry count
  final DateTime nextRetryAt; // Next retry scheduled date/time
  final bool pendingMigration; // Waiting for migration from a legacy plain box (default: false)
  final String? idempotencyKey; // Idempotency key (null when accepted while enableIdempotencyKey was false)
}
```

#### `DroppedRequest`

Class representing history of requests dropped from queue due to errors.

```dart
class DroppedRequest {
  final String url; // URL of dropped request
  final String method; // HTTP method
  final DateTime droppedAt; // Date/time dropped
  final String dropReason; // Drop reason ("4xx_error" and so on; "quarantine_limit", "quarantine_expired" or "quarantine_too_large" for the quarantine retention limits; "authentication_required" for skipPausedRequest(); "owner_changed" when not sent because it belongs to another owner; "origin_changed" when not sent because its destination origin changed)
  final int statusCode; // HTTP status code at error (0 for "owner_changed" and "origin_changed")
  final String errorMessage; // Detailed error message
  final bool acknowledged; // Whether it has been shown to the operator (default: false)
  final bool pendingMigration; // Waiting for migration from a legacy plain box (default: false)
  final String? idempotencyKey; // Idempotency key (null for entries recorded before 0.19.0)
  final DateTime? acceptedAt; // First accepted (null for entries recorded before 0.19.0)
}
```

#### `QuarantinedRequest`

Class representing a mutating request the upstream rejected, moved to the quarantine store.

```dart
class QuarantinedRequest {
  final String id; // Identifier inside the quarantine store (used to resend or discard)
  final String url; // URL of the quarantined request
  final String method; // HTTP method
  final DateTime quarantinedAt; // Date/time quarantined
  final DateTime queuedAt; // Date/time stored in the queue before quarantine
  final DateTime acceptedAt; // First accepted (never changes across a retry)
  final String reason; // Quarantine reason ("4xx_error"; "authentication_required" for skipPausedRequest(); "owner_changed" when not sent because it belongs to another owner; "origin_changed" when not sent because its destination origin changed)
  final int statusCode; // HTTP status code returned by the upstream (0 for "owner_changed" and "origin_changed")
  final String errorMessage; // Detailed error message
  final bool pendingMigration; // Waiting for migration from a legacy plain box; cannot be resent or discarded (default: false)
  final String? idempotencyKey; // Idempotency key (null when accepted while enableIdempotencyKey was false)
  final String? responseBodyPreview; // Start of the refusing response body (only when quarantineResponseBodyMaxBytes is above 0 and the request was quarantined after a 4xx; null otherwise)
}
```

The body is retained but not returned in this list. Use `retryQuarantinedRequest(id)` to resend it. `responseBodyPreview` may contain personal data and is left out of the admin endpoint list ("Response Body Kept with a Quarantined Request" in [5]).

#### `QueueExcludeRule`

Class representing a rule for update requests that are never queued.

```dart
class QueueExcludeRule {
  final String path; // Path pattern the rule applies to
  final List<String> methods; // Methods covered (empty = every update method)
  final ProxyResponseConfig response; // Response returned instead (default: 503 / JSON)
}
```

#### `QueueOwnerResolver` and `QueueOwnerContext`

The function set as `ProxyConfig.queueOwnerResolver` to tell who signed in, and its argument ("Owner of Queued Requests" in [5]). The context is built when a request matching `authResumePaths` is answered with a 2xx or 3xx by the upstream.

```dart
typedef QueueOwnerResolver = String? Function(QueueOwnerContext context);

class QueueOwnerContext {
  final String method; // HTTP method of the sign-in request
  final String path; // Path of the sign-in request (starts with "/", no query)
  final Map<String, String> queryParameters; // Query parameters
  final Map<String, String> requestHeaders; // Headers sent by the WebView
  final List<int> requestBody; // Request body (empty for GET and HEAD)
  final int statusCode; // Status code returned by the upstream (2xx or 3xx)
  final Map<String, String> responseHeaders; // Upstream response headers (several Set-Cookie headers joined into one value)
  final List<int> responseBody; // Upstream response body, after removing Content-Encoding
  String get requestBodyText; // Request body read as UTF-8 (malformed bytes become U+FFFD)
  String get responseBodyText; // Response body read as UTF-8 (malformed bytes become U+FFFD)
  Object? get requestJson; // Request body parsed as JSON (null when it is not JSON)
  Object? get responseJson; // Response body parsed as JSON (null when it is not JSON)
  Map<String, String> get requestFormFields; // Form fields (only for Content-Type application/x-www-form-urlencoded; the last value wins)
  String? requestHeader(String name); // Request header, ignoring the case of the name
  String? responseHeader(String name); // Response header, ignoring the case of the name
}
```

A non-empty return value becomes the current owner; `null` or an empty string leaves it unchanged. `toString()` leaves the bodies out.

#### `QueueResendResult`

Class representing the outcome of one resend attempt. The body is never retained. `url` is the full URL including the query. `toMap({bool includeQuery = true})` with `includeQuery: false` returns a map whose `url` has no query or fragment (the status endpoint uses it).

```dart
class QueueResendResult {
  final String url; // URL the request was sent to
  final String method; // HTTP method
  final int statusCode; // Upstream status code (0 when unreachable, or when not sent because it belongs to another owner or its destination origin changed)
  final bool success; // Whether the upstream accepted the request
  final String? idempotencyKey; // Key that was attached
  final String? dropReason; // Why it left the queue
  final bool willRetry; // Whether it stays queued for another attempt
  final DateTime attemptedAt; // When the attempt finished (UTC)
}
```

#### `RequestStatus` and `RequestState`

State of an update request, looked up by its idempotency key. Carries no body, headers or URL.

```dart
enum RequestState { queued, quarantined, delivered, dropped, unknown }

class RequestStatus {
  final String idempotencyKey; // Key that was looked up (surrounding whitespace removed)
  final RequestState state; // Where the request stands
  final DateTime? acceptedAt; // When first accepted (UTC; null when unknown)
  final int? statusCode; // Upstream status code (quarantined and dropped only)
  Map<String, dynamic> toMap(); // Same shape as one item of the status endpoint's requests
}
```

#### `ProxyStats`

Class representing overall proxy server statistics.

```dart
class ProxyStats {
  final int totalRequests; // Total request count (cumulative since startup)
  final int cacheHits; // Cache hit count
  final int cacheMisses; // Cache miss count
  final double cacheHitRate; // Cache hit rate (0.0~1.0)
  final int queueLength; // Current queue length
  final int droppedRequestsCount; // Dropped request count
  final int unacknowledgedDroppedCount; // Dropped history entries not yet acknowledged
  final int quarantinedCount; // Number of quarantined requests
  final QueuePauseReason? queuePausedReason; // Why sending from the queue is stopped (null when it is not)
  final DateTime? queuePausedUntil; // When sending resumes on its own (UTC; rateLimited only)
  final DateTime startedAt; // Proxy server start date/time
  final Duration uptime; // Operation time
}

enum QueuePauseReason {
  authenticationRequired, // A queued request was answered with one of authRequiredStatusCodes ([5])
  rateLimited, // A queued request was answered with 429 and sending is held until it is due ([5])
  ownerUnresolved // queueOwnerResolver could not tell who signed in; also restoreCookies() without queueOwnerId, clearCookies() removing the session, or an altered owner record ("Owner of Queued Requests" in [5])
}
```

#### `CacheStats`

Class representing cache system-specific statistics.

```dart
class CacheStats {
  final int totalEntries; // Total cache entry count
  final int freshEntries; // Fresh state entry count
  final int staleEntries; // Stale state entry count
  final int expiredEntries; // Expired state entry count
  final int totalSize; // Total cache size (bytes)
  final double hitRate; // Cache hit rate (0.0~1.0)
  final double staleUsageRate; // Stale cache usage rate (offline support indicator)
}
```

#### `WarmupResult`

Class representing results of cache pre-update (Warmup) process.

```dart
class WarmupResult {
  final int successCount; // Number of successful updates
  final int failureCount; // Number of failed updates
  final Duration totalDuration; // Time taken for entire process
  final List<WarmupEntry> entries; // Detailed results for each path
}

/// Type definition for Warmup progress callback function
typedef WarmupProgressCallback = void Function(int completed, int total);

/// Type definition for Warmup error callback function
typedef WarmupErrorCallback = void Function(String path, String error);

class WarmupEntry {
  final String path; // Path to update
  final bool success; // Success/failure of update
  final int? statusCode; // HTTP status code (only on success)
  final String? errorMessage; // Error message (only on failure)
  final Duration duration; // Time taken for this process
  final String? referencedFrom; // Path of the HTML that referenced it (null when listed directly)
}
```

#### `ProxyConfig`

Class representing proxy server configuration.

```dart
class ProxyConfig {
  final String origin; // Upstream server URL (required)
  final String host; // Host to bind (default: "127.0.0.1"; only 127.0.0.0/8, ::1 or localhost)
  final int port; // Port to bind (0=automatic assignment)
  final int cacheMaxSize; // Upper limit on the total body size of the response cache (bytes, default: 200 MB, 0 = no limit)
  final Map<String, int> cacheTtl; // TTL setting by Content-Type (seconds)
  final Map<String, int> cacheStale; // Stale period setting by Content-Type (seconds)
  final List<String> forceCachePaths; // Paths stored despite no-store (default: empty)
  final bool cacheUserScopedResponses; // Store user-scoped responses (default: true; served per owner with queueOwnerResolver; "User-Scoped Responses" in [8])
  final List<String> mirroredOrigins; // Other origins relayed through the proxy (default: empty)
  final int upstreamFailureThreshold; // Consecutive failures treated as unreachable (default: 3, 0=disabled)
  final String upstreamProbePath; // Path used by the reachability probe (default: "/")
  final String upstreamProbeMethod; // HTTP method used by the probe (default: "HEAD")
  final Duration upstreamProbeTimeout; // Probe timeout (default: 3 seconds)
  final List<int> upstreamProbeBackoffSeconds; // Probe interval (default: [1, 2, 5, 10, 30])
  final Duration connectTimeout; // Connection timeout (default: 5 seconds)
  final Duration requestTimeout; // Deadline for one whole request (default: 20 seconds)
  final List<int> retryBackoffSeconds; // Retry backoff interval
  final bool enableIdempotencyKey; // Attach an idempotency key (default: true)
  final String idempotencyHeaderName; // Idempotency key header name (default: "Idempotency-Key")
  final Duration idempotencyRetention; // Retention of completed keys (default: 24 hours)
  final List<QueueExcludeRule> queueExcludePaths; // Updates never queued (default: empty)
  final Set<int> authRequiredStatusCodes; // Authentication-required codes that pause the queue (default: empty)
  final List<String> authResumePaths; // Sign-in paths that resume a paused queue (default: empty)
  final QueueOwnerResolver? queueOwnerResolver; // Function that tells who signed in (default: null = owners are not recorded or compared)
  final bool enableAcceptedAtHeader; // Report the acceptance time (default: true)
  final String acceptedAtHeaderName; // Acceptance time header (default: "X-Offline-Accepted-At")
  final bool enableReplayHeader; // Mark requests sent from the queue (default: true)
  final String replayHeaderName; // Header marking requests sent from the queue (default: "X-Offline-Replay")
  final bool enableUpstreamCompression; // Compress the upstream link with gzip (default: true)
  final bool encryptResponseCache; // Encrypt the response cache (default: true)
  final DropPolicy dropPolicy; // How a request that stopped retrying is handled (default: quarantine)
  final int quarantineMaxCount; // Maximum number of quarantined requests (default: 1000, 0 = no limit)
  final Duration quarantineRetention; // Retention of quarantined requests (default: 30 days, Duration.zero = no limit)
  final int quarantineMaxBytes; // Total size limit of quarantined requests (default: 20 MB, 0 = no limit)
  final int quarantineResponseBodyMaxBytes; // Bytes of the response body kept with a request quarantined after a 4xx (default: 0 = none, at most 65536)
  final int droppedRequestMaxCount; // Maximum number of dropped history entries (default: 1000, 0 = no limit)
  final Duration droppedRequestRetention; // Retention of dropped history entries (default: 30 days, Duration.zero = no limit)
  final int maxRequestBodyBytes; // Largest request body accepted (bytes, default: 10 MiB, range 1024 to 256 MiB; beyond it 413)
  final int queueMaxCount; // Maximum number of queued requests (default: 1000, range 1 to 100000; beyond it the request is not stored, 503)
  final int queueMaxBytes; // Total size limit of the queue (bytes, default: 50 MiB, range 1 MiB to 1 GiB; beyond it the request is not stored, 503)
  final ProxyResponseConfig queuedResponse; // Response for a queued request (default: 202 / JSON)
  final ProxyResponseConfig offlineMissResponse; // Response when nothing can be served (default: 504 / JSON)
  final bool enableAdminApi; // Enable admin API (development only)
  final bool requireAccessToken; // Refuse requests without the secret with 403 (default: true; false up to 0.25.0)
  final bool addCorsHeaders; // Add CORS headers for the origins in corsAllowedOrigins to responses other than the internal endpoints (default: false; true up to 0.25.0)
  final List<String> corsAllowedOrigins; // Origins that get CORS headers (default: []; '*' alone allows every origin; start() refuses an empty list with addCorsHeaders: true)
  final Set<String> forwardWebViewCookieNames; // Names of WebView cookies passed on upstream (default: {}; '*' alone passes every cookie but the access token, as in 0.25.0; start() refuses a name that is not an RFC 6265 token, accessTokenCookieName, or '*' mixed with names)
  final bool enableWebStorageInheritance; // WebStorage inheritance bridge (default: false)
  final String logLevel; // Log level ("debug", "info", "warn", "error")
  final bool includeQueryInEvents; // Keep the query and fragment in event URLs (default: false; always kept up to 0.25.0)
  final List<String> startupPaths; // Default paths of warmupCache() when paths is omitted (start() does not fetch them)
  final int preferredPort; // Port to use when available (0=unspecified)
  final String healthCheckPath; // Health check path (default: "/__offline_web_proxy/health")
  final String statusPath; // Status path (default: "/__offline_web_proxy/status", empty = disabled)
  final Duration healthCheckInterval; // Periodic health check interval (Duration.zero=disabled)
  final Duration serverIdleTimeout; // Internal server idle timeout (default: 120 seconds)
  final int maxRestartAttemptsPerMinute; // Rebind limit per minute (default: 5)
  final String? offlineFallbackHtml; // Replacement HTML for offline responses (null=built-in page)
  final String? gatewayTimeoutHtml; // Replacement HTML for timeout responses (null=built-in page)
  final bool enableOfflinePageAutoReload; // Auto-reload of the fallback page (default: true)
  final bool enableAutoReloadContinuation; // Reload of a 504 page reached by an automatic reload (default: true)
  final bool enableGatewayTimeoutAutoReload; // Auto-reload of the 504 page from the moment it is shown (default: false)
  final Duration autoReloadPollInterval; // Interval for reading the status (default: 3 seconds, between 100 milliseconds and 24 hours)
  final Duration autoReloadQueueWaitTimeout; // Longest wait for queued requests (default: 10 seconds, zero = no wait)
  static const String recoveryScriptPlaceholder = '<!--offline-web-proxy:recovery-->'; // Marker in replacement HTML
}
```

A negative value for any of the five retention settings makes `start()` throw `ProxyStartException` (see "Retention Limits" in [5]). So does a `quarantineResponseBodyMaxBytes` outside 0 to 65536, and a `queueOwnerResolver` set while `authResumePaths` is empty. So does a `forwardWebViewCookieNames` that holds a name that is not an RFC 6265 token (one containing spaces, `=`, `;`, `,`, quotes and the like, or an empty string), `OfflineWebProxy.accessTokenCookieName`, or `'*'` mixed with other names (see "Cookie Header" in [14]). So does a `host` that is not loopback (an IPv4 address in `127.0.0.0/8`, `::1` or `localhost`; see "Restricting the Listening Host" in [2]). So does a `maxRequestBodyBytes` (1024 to 268435456), `queueMaxCount` (1 to 100000) or `queueMaxBytes` (1 MiB to 1 GiB) out of range (see "Queue and Request Body Limits" in [5]). So does `addCorsHeaders: true` with an empty `corsAllowedOrigins`, a `corsAllowedOrigins` value that cannot be read as an origin, or `'*'` mixed with other values (checked even when `addCorsHeaders` is `false`; see "CORS Headers" in [2]).

#### `DropPolicy`

Enum representing how a mutating request that stopped retrying is handled.

```dart
enum DropPolicy {
  quarantine, // Move it to the quarantine store with its body (default). A request that alone exceeds quarantineMaxBytes keeps no body and is recorded in the dropped history as quarantine_too_large ([5])
  drop // Keep only a history entry and discard it (the body is not retained)
}
```

Use `quarantine` when losing a request means losing business data, such as a sales record.

#### `ProxyResponseConfig`

Class representing a response the proxy generates on its own.

```dart
class ProxyResponseConfig {
  final int statusCode; // Status code of the generated response
  final String contentType; // Value of the Content-Type header
  final String body; // Response body
}
```

Used by `ProxyConfig.queuedResponse` (default: 202 / `{"queued":true}`) and `ProxyConfig.offlineMissResponse` (default: 504 / `{"offline":true}`). Specify a format the web application can parse.

#### `ProxyEvent`

Class representing proxy server event information (for real-time monitoring).

```dart
class ProxyEvent {
  final ProxyEventType type; // Event type
  final String url; // Related URL (without the query and fragment by default; see "URLs in Events" in [18])
  final DateTime timestamp; // Event occurrence date/time
  final Map<String, dynamic> data; // Additional information
}

enum ProxyEventType {
  serverStarted, // Server started
  serverStopped, // Server stopped
  requestReceived, // Request received
  redirectHandled, // Upstream redirect resolved and handled
  cacheHit, // Cache hit
  cacheMiss, // Not served from the cache because the owner differs (not raised for a plain miss)
  cacheStaleUsed, // Stale cache used
  cacheSkipped, // Matched a stored path but was skipped for safety
  requestQueued, // Request queued
  queueDrained, // Queue send completed
  queueResendAttempted, // Outcome of one resend attempt
  requestDropped, // Request dropped
  requestQuarantined, // Request moved to the quarantine store
  networkOnline, // Network restored
  networkOffline, // Network disconnected
  upstreamCircuitOpened, // Upstream considered unreachable and forwarding stopped
  upstreamCircuitClosed, // Upstream confirmed reachable and forwarding resumed
  cacheCleared, // Cache cleared (clearCache())
  cacheEvicted, // Old responses removed because cacheMaxSize was exceeded
  errorOccurred, // Error occurred
  serverUnavailable, // Responsiveness check failed and recovery was not possible
  serverRecovered, // Recovered by rebinding
  cookieStorageDiscarded, // Discarded a cookie box that did not match the key
  authenticationRequired // Paused sending from the queue on an authentication-required answer
}
```

The `data` of `cacheSkipped` carries why the response was not stored.

- `reason`: One of `set-cookie`, `vary` or `authorization` (the safety exclusions of `forceCachePaths`); `cacheMaxSize` when the body alone exceeds `cacheMaxSize`; `cacheOpening` when, while the response cache is being opened after startup, the bodies held to be stored once it is open would exceed the limit (16 MiB) ("When the Cache Is Opened" in [8]); `userScoped` when `cacheUserScopedResponses: false` kept a user-scoped response out; `ownerChanged` when a sign-in started or the owner changed during the fetch or while waiting for the cache to open ("User-Scoped Responses" in [8])

`cacheMiss` is raised only when a response stored per user is not served because its owner differs from the current owner (including an entry with an owner read while there is no owner yet, and an entry tagged `none` read after an owner is set). Its `data` carries `reason: ownerMismatch`. A plain miss, with nothing stored, raises nothing ("User-Scoped Responses" in [8]).

The `data` of `cacheEvicted` holds `reason` (`cacheMaxSize`), `evictedCount` (entries) and `evictedBytes` (body bytes). `cacheCleared` is raised only when `clearCache()` removes everything.

The `data` of `queueResendAttempted` carries the outcome of one resend. The body is never included.

- `url`, `method`: The request that was resent (`url` drops the query and fragment by default; see "URLs in Events" in [18])
- `statusCode`: The upstream status code, or `0` when it could not be reached or when the request was not sent because it belongs to another owner (`owner_changed`) or its destination origin changed (`origin_changed`)
- `success`: Whether the upstream accepted the request
- `idempotencyKey`: The key that was attached, or `null`
- `dropReason`: Why it left the queue, or `null` on success or retry
- `willRetry`: Whether it stays queued for another attempt
- `attemptedAt`: When the attempt finished (ISO 8601 in UTC)

The `data` of `queueDrained` carries `statusCode` and `idempotencyKey`.

The `data` of `requestQuarantined` carries the following metadata.

- `quarantineId`: Identifier inside the quarantine store (used by `retryQuarantinedRequest` and friends)
- `statusCode`: Status code returned by the upstream
- `reason`: Quarantine reason (`"4xx_error"`; `"authentication_required"` for `skipPausedRequest()`; `"owner_changed"` when not sent because it belongs to another owner; `"origin_changed"` when not sent because its destination origin changed)

The `data` of `requestDropped` carries the following metadata.

- `statusCode`: Status code returned by the upstream (for a request moved out of the quarantine store, the value from the quarantine; `0` for `owner_changed` and `origin_changed`)
- `dropReason`: Why the request was removed (`"4xx_error"` and so on; `quarantine_limit`, `quarantine_expired` or `quarantine_too_large` for the quarantine retention limits; `authentication_required` for `skipPausedRequest()`; `owner_changed` when not sent because it belongs to another owner; `origin_changed` when not sent because its destination origin changed)
- `quarantineId`: Identifier inside the quarantine store, when a count, age or total size limit moved the request out of it

The `data` of `cookieStorageDiscarded` carries the following metadata.

- `reason`: Why the cookie box was discarded (name of the `StorageIntegrityFailure`)

The `url` of `authenticationRequired` is the URL of the request that paused the queue, and `data` carries the following metadata.

- `statusCode`: Status code returned by the upstream
- `idempotencyKey`: Idempotency key of the request (`null` when there is none)
- `queueId`: Key of the request in the queue

For `errorOccurred` raised when the response cache cannot be opened, `data` carries `phase` (`cacheOpen`) and `error` ("When the Cache Is Opened" in [8]).

For `errorOccurred` raised when a request that hides `.` or `..` behind encoding or the like is refused, `data` carries `phase` (`requestPath`), `reason` (`dotSegment` or `malformedPercentEncoding`) and `method` (see "Path Validation" in [2]).

For `errorOccurred` raised when a response cannot be stored in the cache, `data` carries `phase` (`cacheResponse`), `error` (the type of the exception) and `reason` (`storageFailure`). The message of the exception is not included.

For `errorOccurred` raised when a request is not stored because it would exceed the queue limits, `data` carries `phase` (`queueLimit`) and `limit` (`count` for the count limit, `bytes` for the total size limit). `ProxyEvent.url` is the path of the request that was not stored (without the query by default; see "URLs in Events" in [18] and "Queue and Request Body Limits" in [5]).

For `errorOccurred` raised when the idempotency key records are rebuilt, `data` carries `phase` (`idempotencyStoreRecovery`) and `error` ("Retention Period" in [6]).

For `errorOccurred` raised by the storage of the web storage snapshot, `data` carries `phase` and `error` (the exception type, never its message). `ProxyEvent.url` is empty ("Web Storage Bridge" in [5]).

- `webStorageRecovery`: The encrypted box could not be opened or held a value it never stores, and was rebuilt
- `webStorageEncryptionCleanup`: The encrypted box could not be deleted when the key was replaced or the recovery API deleted the key
- `webStorageMigration`: The plain box of 0.25.0 and earlier could not be moved, or could not be deleted with the bridge off. The plain box is kept and handled again at the next start

For `errorOccurred` raised when the owner of queued requests cannot be determined or saved, `data` carries `phase` (`queueOwnerResolve` for determining, `queueOwnerPersist` for saving) and `error`. `error` carries only the type of the exception (or a short reason for a failure that is not an exception), never its message ("Owner of Queued Requests" in [5]).

For `errorOccurred` raised when a start cannot trust the owner record and pauses the queue, `data` carries `phase` (`queueOwnerLoad`) and `reason` (`tagMismatch` when the tag does not match, `recordMissing` when requests with an owner are queued but no record exists). `ProxyEvent.url` is an empty string ("Storing Owners" in [5]).

For `errorOccurred` raised when a request is not stored because the storage is unusable or the lock for adding to the queue cannot be acquired, `data` carries `phase` (`queueSave`) and `reason` (`storageUnavailable` or `lockTimeout`). `ProxyEvent.url` is the path of the request (without the query by default). The headers and body of the request are not included ("When storing fails" in [10]).

For `errorOccurred` raised when a cookie from the upstream is not saved, `data` carries `operation` (`cookieSave`) and `reason`. For a cookie breaking the acceptance rules, `reason` carries the reason for the rejection (`domainMismatch`, `ipDomain`, `singleLabelDomain`, `mirroredOriginDomain`, `insecureSecure`, `hostPrefix`, `securePrefix` or `secureOverwrite`; "Acceptance Rules for Upstream Set-Cookie" in [4]) and `cookieName` the cookie name. For a queue response that is not saved, `reason` carries `cookieJarReset`, `signInInProgress` or `queueOwnerChanged` ("Set-Cookie in Queue Responses" in [5]) and `cookieName` the cookie name. For any other failure, `reason` carries `invalidSetCookie` or `storageFailure` (including an unavailable storage) and `error` the type of the exception. Neither the `Set-Cookie` value nor the message of the exception is included ("URLs in Events" in [18]).

For `errorOccurred` raised by the legacy plain box migration and the retention limits, `data` carries `operation` (`legacyStorageDelete` or `legacyStorageMigration` for the migration, `retentionLimit` for the retention limits) and `error`. With `legacyStorageDelete`, `box` holds the name of the legacy plain box.

The `data` of `upstreamCircuitOpened` carries the following metadata.

- `consecutiveFailures`: Consecutive failure count when forwarding stopped
- `lastSuccessAt`: Date/time the upstream was last reached (ISO 8601, `null` when there is none)

The `data` of `upstreamCircuitClosed` carries the following metadata.

- `lastSuccessAt`: Date/time reachability was confirmed (ISO 8601)

The `data` of `serverUnavailable` and `serverRecovered` carries the following metadata.

- `cause`: Name of the `ProxyRecoveryCause`
- `previousPort`: Port before recovery
- `newPort`: Port after recovery (`null` on failure)
- `portChanged`: Whether the port changed
- `downtimeMs`: Estimated recent downtime in milliseconds (`null` when unknown)
- `restartCount`: Number of rebinds performed
- `probeError`: Detail of the responsiveness check or rebind failure (`null` when absent)
- `webResourceErrorCode`: Error code passed in when recovery was triggered by a WebView error
- `isMainFrame`: Whether the WebView failure was in the main frame, when recovery was triggered by a WebView error

For `requestReceived`, `data` may include the following metadata. The URL items drop the query and fragment by default ("URLs in Events" in [18]):

- `proxyRequestUrl`: Absolute URL received by the proxy
- `resolvedUpstreamUrl`: Upstream URL restored by the resolver API
- `resolvedProxyUrl`: Proxy URL that should be loaded in WebView
- `navigationDisposition`: Name of `ProxyNavigationDisposition`
- `navigationReason`: Name of `ProxyNavigationReason`
- `usedLoopbackAlias`: Whether `localhost` and `127.0.0.1` alias handling was used
- `usedSourceUrl`: Whether a relative target was resolved using `sourceUrl`
- `isStaticResource`: Whether the request was classified as a proxy-local static resource

For `redirectHandled`, `data` may include the following metadata. The URL items, including `locationHeader`, drop the query and fragment by default. Only `externalUrl` is always the full URL with its query, because it is the only way for the app to learn what to launch; it is meant to be executed by the app, so do not write it to logs ("URLs in Events" in [18]):

- `proxyRequestUrl`: Absolute proxy URL that triggered the redirect
- `sourceUpstreamUrl`: Upstream request URL used to resolve `Location`
- `redirectStatusCode`: Upstream redirect status code
- `locationHeader`: Raw `Location` header value from upstream
- `redirectAction`: `ProxyWebViewNavigationAction` name
- `normalizedTargetUrl`: Normalized target URL after relative resolution
- `resolvedUpstreamUrl`: Resolved upstream URL for the redirect target
- `resolvedProxyUrl`: Proxy URL returned to WebView after rewrite
- `externalUrl`: URL to hand to the app for external launch (always the full URL with its query; do not log it)
- `navigationDisposition`: `ProxyNavigationDisposition` name
- `navigationReason`: `ProxyNavigationReason` name

#### `ProxyRecoveryResult`

Class representing the result of a responsiveness check and recovery.

```dart
class ProxyRecoveryResult {
  final ProxyRecoveryCause cause; // Result category
  final bool restarted; // Whether a rebind was performed
  final int? port; // Port after recovery (null when not started)
  final bool portChanged; // Whether the port changed
  final Uri? reloadUri; // URI the app should reload
  final int? downtimeMs; // Estimated recent downtime in milliseconds
  final Object? error; // Cause of a recovery failure
}

enum ProxyRecoveryCause {
  healthy, // Responded, no rebind needed
  notStarted, // Called before start(), out of scope
  socketDead, // No response, rebind performed
  stalePort, // Port mismatch, rewriting required
  unrelated, // Failure unrelated to the proxy
  recoveryFailed // Rebind failed or attempt limit exceeded
}
```

#### `ProxyDiagnostics`

Class representing diagnostics for health monitoring and recovery.

```dart
class ProxyDiagnostics {
  final bool isRunning; // Running state according to the internal flag
  final int? port; // Current port
  final int preferredPort; // Configured preferred port
  final int? persistedPort; // Persisted previously bound port
  final DateTime? startedAt; // Start time
  final DateTime? lastProbeAt; // Last responsiveness check time
  final bool? lastProbeSucceeded; // Result of the last responsiveness check
  final int restartCount; // Number of rebinds performed
  final ProxyRecoveryCause? lastRecoveryCause; // Category of the last recovery
  final String? lastRecoveryError; // Detail of the last recovery failure
  final int? lastDowntimeMs; // Estimated recent downtime in milliseconds
  final bool isOnline; // Online decision based on link-layer connectivity
  final OnlineDecisionSource onlineDecisionSource; // What isOnline is based on
  final bool isUpstreamReachable; // Whether requests can actually be forwarded
  final UpstreamCircuitState upstreamCircuitState; // Circuit breaker state
  final int consecutiveUpstreamFailures; // Consecutive attempts that could not reach the upstream
  final DateTime? lastUpstreamSuccessAt; // Date/time the upstream was last reached
  final DateTime? lastCookieStorageDiscardedAt; // When this instance last discarded the cookie box (null when it has not)
  final StorageIntegrityFailure? lastCookieStorageDiscardReason; // Why it was discarded (null when it has not)
}
```

`isOnline` through `lastUpstreamSuccessAt` are required arguments. Code that constructs `ProxyDiagnostics` directly has to supply them. `lastCookieStorageDiscardedAt` and `lastCookieStorageDiscardReason` are optional arguments.

#### `UpstreamCircuitState`

Enum representing the state of the upstream reachability circuit breaker.

```dart
enum UpstreamCircuitState {
  closed, // Considered reachable; requests are forwarded as usual
  open, // Considered unreachable; requests go to the fallback without forwarding
  halfOpen // A reachability probe is in flight
}
```

#### `OnlineDecisionSource`

Enum representing what `ProxyDiagnostics.isOnline` is based on.

```dart
enum OnlineDecisionSource {
  initial, // Connectivity read during start() (including the fallback when it cannot be read)
  linkLayer // A connectivity change event received after startup
}
```

#### `ProxyStorageBox`

Enum representing the boxes the proxy stores encrypted.

```dart
enum ProxyStorageBox {
  cookies, // Cookies (proxy_cookies_secure)
  queue, // Queue (proxy_queue_secure)
  quarantine, // Quarantine store (proxy_quarantined_requests_secure)
  droppedRequests // Dropped history (proxy_dropped_requests_secure)
}
```

#### `StorageBoxCheckResult`

Enum representing the result of checking an encrypted box file against the key (see "Checking an Encrypted Box" in [4]).

```dart
enum StorageBoxCheckResult {
  empty, // The file is missing or has no content
  match, // The first record matches the key
  noMismatch, // The first record is partly written and no record matches the key (opened as is)
  mismatch, // The first record does not match the key and no record matches
  corrupted, // The head is damaged, but a later record matches the key
  aborted, // The check exceeded the time limit
  notVerified // Not checked because no usable key exists (the box has content)
}
```

#### `StorageIntegrityFailure`

Enum representing why the encrypted storage cannot be used, or why the cookie box was discarded.

```dart
enum StorageIntegrityFailure {
  temporarilyUnavailable, // The key cannot be read for now, for example while the device is locked
  keyUnreadable, // Reading the key keeps failing
  keyMissing, // There is no key
  keyInvalid, // The key is malformed (empty, not Base64, or not 32 bytes)
  keyMismatch, // An encrypted box does not match the key
  corrupted, // An encrypted box is damaged at its head
  verificationAborted, // Checking an encrypted box exceeded the time limit
  keyWriteFailed // A new key could not be written to secure storage
}
```

#### `StorageRecoveryRejection`

Enum representing why the recovery API did nothing.

```dart
enum StorageRecoveryRejection {
  proxyActive, // A proxy is running or starting
  temporarilyUnavailable, // The key cannot be read for now, for example while the device is locked
  startWillSucceed, // No box needs deleting; retry start() (also after keyWriteFailed)
  verificationTimedOut // Checking a box again exceeded the per-box limit (2 minutes); nothing was deleted. Retry later (added in 0.26.0)
}
```

- `verificationTimedOut` was added in 0.26.0. A `switch` that covers every `StorageRecoveryRejection` value must handle it

#### `EncryptedStorageRecoveryResult`

Class representing the result of the recovery API.

```dart
class EncryptedStorageRecoveryResult {
  final bool performed; // Whether anything was deleted or rebuilt
  final StorageRecoveryRejection? rejection; // Why nothing was done (null when performed is true)
  final Set<ProxyStorageBox> deletedBoxes; // Deleted boxes
  final Set<ProxyStorageBox> rebuiltBoxes; // Rebuilt boxes (a corrupted box loses the records at its head, count unknown; an aborted box truncated to 0 bytes loses nothing)
  final Set<ProxyStorageBox> keptBoxes; // Boxes with content kept as they were
  final bool keyDeleted; // Whether the key in secure storage was deleted
}
```

#### `Semaphore`

Internal utility that caps the number of concurrent operations. It is used to limit concurrent upstream connections and to bound warmup concurrency.

```dart
class Semaphore {
  final int maxCount; // Maximum number of concurrent operations

  Semaphore(this.maxCount);

  // Acquires a slot, waiting when none is free and throwing TimeoutException past the timeout
  Future<void> acquire({Duration timeout = const Duration(seconds: 30)});

  // Releases a slot
  void release();
}
```

- **Status**: It is reachable because it is declared in the library file, but it exists for the proxy's internal implementation. It may move out of the public surface in a future version, so depending on it from application code is discouraged

#### Exception Classes

Exception classes that may occur during proxy operations.

```dart
// Proxy server startup failure
class ProxyStartException implements Exception {
  final String message;
  final Exception? cause;
}

// Encrypted storage cannot be used (thrown by start() as is, carried as the cause by cookie APIs)
class StorageIntegrityException extends ProxyStartException {
  final StorageIntegrityFailure failure; // Why the storage cannot be used
  final Map<ProxyStorageBox, StorageBoxCheckResult> boxResults; // Check result of every encrypted box, cookies included
  final Object? error; // Original error, including errors that are not Exceptions
}

// Unexpected failure while recovering encrypted storage
class StorageRecoveryException implements Exception {
  final String message;
  final Object? error;
}

// Proxy server stop failure
class ProxyStopException implements Exception {
  final String message;
  final Exception? cause;
}

// Port binding failure
class PortBindException implements Exception {
  final int port;
  final String message;
}

// Cache operation failure
class CacheOperationException implements Exception {
  final String operation; // "clear", "get", "put", etc.
  final String message;
  final Exception? cause;
}

// Cookie operation failure
class CookieOperationException implements Exception {
  final String operation; // "get", "clear", "save", etc.
  final String message;
  final Exception? cause;
}

// Queue operation failure
class QueueOperationException implements Exception {
  final String operation; // "get", "clear", "add", etc.
  final String message;
  final Exception? cause;
}

// Statistics retrieval failure
class StatsOperationException implements Exception {
  final String message;
  final Exception? cause;
}

// Network error
class NetworkException implements Exception {
  final String message;
  final Exception? cause;
}

// Warmup process failure
class WarmupException implements Exception {
  final String message;
  final List<WarmupEntry> partialResults; // Partially successful results
  final Exception? cause;
}
```