/// # offline_web_proxy
///
/// Flutter WebView内で動作するオフライン対応ローカルプロキシサーバ。
/// 既存のWebシステムをモバイルアプリでシームレスに動作させ、
/// オンライン/オフライン状態を意識する必要をなくします。
///
/// ## 主な機能
///
/// * **インテリジェントキャッシング**: RFC準拠のキャッシュ制御とオフライン戦略
/// * **リクエストキューイング**: オフライン時のPOST/PUT/DELETEリクエストの自動キュー。
///   キュー・隔離・ドロップ履歴は AES-256 で暗号化して保存し、隔離と履歴には保持上限を設ける
/// * **Cookie管理**: AES-256暗号化による安全なCookie永続化
/// * **静的リソース配信**: `assets/static/` 配下を起動時に走査し、同梱アセットとして配信
/// * **シームレスなオフライン対応**: 透過的なオンライン/オフライン切り替え
///
/// ## クイックスタート
///
/// ```dart
/// import 'package:offline_web_proxy/offline_web_proxy.dart';
///
/// final proxy = OfflineWebProxy();
/// final config = ProxyConfig(
///   origin: 'https://your-api-server.com',
///   port: 0, // ポート自動割り当て
///   preferredPort: 8787, // 利用可能なら固定ポートを優先する
/// );
///
/// // プロキシサーバを起動
/// final port = await proxy.start(config: config);
/// print('Proxy running on http://127.0.0.1:$port');
///
/// // requireAccessToken は既定で有効のため、WebView がページを読み込む前に
/// // 起動ごとの秘密値を proxy の origin へ Cookie として置く（webview_flutter）
/// await WebViewCookieManager().setCookie(
///   WebViewCookie(
///     name: OfflineWebProxy.accessTokenCookieName,
///     value: proxy.accessToken!,
///     domain: proxy.baseUri!.host,
///   ),
/// );
///
/// // WebViewで使用
/// webViewController.loadUrl('http://127.0.0.1:$port/your-app-path');
/// ```
///
/// ## アーキテクチャ
///
/// プロキシはWebViewからのHTTPリクエストを横取りして:
/// 1. **オンライン時**: リクエストを上流サーバに転送し、レスポンスをキャッシュ
/// 2. **オフライン時**: キャッシュから配信、または更新リクエストをキューに保存
/// 3. **復旧時**: オンライン復帰時にキューされたリクエストを自動的に消化
///
/// ## キャッシュ戦略
///
/// * **Fresh**: TTL内、即座に配信
/// * **Stale**: TTL切れだがStale期間内、オンラインなら検証
/// * **Expired**: Stale期間外、クリーンアップ時に削除
///
/// 設定オプションは [ProxyConfig] を、詳細な技術仕様は
/// [specs.md](https://github.com/meibinlab/offline_web_proxy/blob/main/specs.md) を参照してください。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import 'src/exceptions/exceptions.dart';
import 'src/matching/path_pattern.dart';
import 'src/matching/request_target_check.dart';
import 'src/models/cache_entry.dart';
import 'src/models/cache_stats.dart';
import 'src/models/cookie_header_builder.dart';
import 'src/models/cookie_info.dart';
import 'src/models/cookie_record.dart';
import 'src/models/cookie_rejection.dart';
import 'src/models/cookie_restore_entry.dart';
import 'src/models/cookie_save_failure.dart';
import 'src/models/drop_policy.dart';
import 'src/models/dropped_request.dart';
import 'src/models/online_decision_source.dart';
import 'src/models/proxy_config.dart';
import 'src/models/proxy_diagnostics.dart';
import 'src/models/proxy_event.dart';
import 'src/models/proxy_navigation_resolution.dart';
import 'src/models/proxy_recovery_result.dart';
import 'src/models/proxy_response_config.dart';
import 'src/models/proxy_stats.dart';
import 'src/models/proxy_webview_navigation_recommendation.dart';
import 'src/models/quarantined_request.dart';
import 'src/models/queue_exclude_rule.dart';
import 'src/models/queue_owner_context.dart';
import 'src/models/queue_pause_reason.dart';
import 'src/models/queue_resend_result.dart';
import 'src/models/queued_request.dart';
import 'src/models/request_status.dart';
import 'src/models/response_header_snapshot.dart';
import 'src/models/storage_integrity.dart';
import 'src/models/upstream_circuit_state.dart';
import 'src/models/warmup_result.dart';
import 'src/pages/offline_recovery_page.dart';
import 'src/storage/async_lock.dart';
import 'src/storage/encrypted_storage_integrity.dart';
import 'src/storage/encryption_key_reader.dart';
import 'src/storage/encryption_key_storage.dart';
import 'src/storage/hive_frame_inspector.dart';
import 'src/storage/hive_key.dart';
import 'src/storage/response_cache_store.dart';
import 'src/storage/storage_order.dart';

export 'src/exceptions/exceptions.dart';
export 'src/lifecycle/proxy_lifecycle_guard.dart';
export 'src/models/cache_entry.dart';
export 'src/models/cache_stats.dart';
export 'src/models/cookie_info.dart';
export 'src/models/cookie_restore_entry.dart';
export 'src/models/drop_policy.dart';
export 'src/models/dropped_request.dart';
export 'src/models/online_decision_source.dart';
export 'src/models/proxy_config.dart';
export 'src/models/proxy_diagnostics.dart';
export 'src/models/proxy_event.dart';
export 'src/models/proxy_navigation_resolution.dart';
export 'src/models/proxy_recovery_result.dart';
export 'src/models/proxy_response_config.dart';
export 'src/models/proxy_stats.dart';
export 'src/models/proxy_webview_navigation_recommendation.dart';
export 'src/models/quarantined_request.dart';
export 'src/models/queue_exclude_rule.dart';
export 'src/models/queue_owner_context.dart';
export 'src/models/queue_pause_reason.dart';
export 'src/models/queue_resend_result.dart';
export 'src/models/queued_request.dart';
export 'src/models/request_status.dart';
export 'src/models/storage_integrity.dart';
export 'src/models/upstream_circuit_state.dart';
export 'src/models/warmup_result.dart';

/// 応答をキャッシュへ保存するときに比べる、上流へ送る前の持ち主の控え。
///
/// * `owner` 控えた時点の持ち主（`OfflineWebProxy._currentQueueOwner`）。
/// * `gateGeneration` 控えた時点の、ログインの転送を始めた回数。
/// * `ownGateCount` この要求そのものが止めている送信の数（0 か 1）。
/// * `signInInProgress` 控えた時点で、他のログインか Cookie の復元が
///   転送中だったかどうか。
typedef _CacheOwnerSnapshot = ({
  String? owner,
  int gateGeneration,
  int ownGateCount,
  bool signInInProgress,
});

/// 応答キャッシュを開いている間に届き、開き終わってから保存する応答。
///
/// * `data` 保存する記録（`_cacheResponseBytes` で組み立てたもの）。
/// * `sizeBytes` 本文の大きさ（バイト）。
/// * `eventUrl` 保存を見送ったときのイベントに載せる URL。
/// * `cacheOwner` 利用者ごとの応答の場合は、上流へ送る前の持ち主の控え。
///   保存する前に、持ち主が変わっていないか確かめ直します。利用者ごとで
///   ない応答は `null`。
typedef _PendingCacheWrite = ({
  Map<String, Object> data,
  int sizeBytes,
  String eventUrl,
  _CacheOwnerSnapshot? cacheOwner,
});

/// 上流への同時接続数の空き待ちが締め切りを超えたことを表す例外。
///
/// 上流サーバの障害ではなく proxy 側の混雑が原因のため、
/// 上流到達性の判定には数えません。
class _UpstreamSlotTimeoutException implements Exception {
  /// 例外を生成します。
  ///
  /// [message] 失敗内容の説明。
  const _UpstreamSlotTimeoutException(this.message);

  /// 失敗内容の説明。
  final String message;

  @override
  String toString() => 'UpstreamSlotTimeoutException: $message';
}

/// キューへの保存の結果。
///
/// `queueId` は保存に使用したキュー ID で、保存しなかった場合は `null`。
/// `queueFull` はキューの上限を超えたため保存しなかった場合に `true` です。
/// `idempotencyConflict` は、同じべき等性キーの要求が持ち主か内容の違う
/// 要求としてキューにあるため保存しなかった場合に `true` です。
typedef _QueueSaveResult = ({
  String? queueId,
  bool queueFull,
  bool idempotencyConflict,
});

/// 保存領域を使えないなど、キューの上限以外の理由で保存しなかった結果。
const _QueueSaveResult _queueNotSaved =
    (queueId: null, queueFull: false, idempotencyConflict: false);

/// 要求本文が受け付ける上限を超えたことを表す例外。
///
/// 本文を読む処理から要求の振り分けへ伝え、`413` 応答に変えるためだけに使い、
/// 利用者へは送出しません。
class _RequestBodyTooLargeException implements Exception {
  /// 例外を生成します。
  ///
  /// [maxBytes] 受け付ける本文の上限（バイト）。
  const _RequestBodyTooLargeException(this.maxBytes);

  /// 受け付ける本文の上限（バイト）。
  final int maxBytes;

  @override
  String toString() => 'RequestBodyTooLargeException: limit $maxBytes bytes';
}

/// Box の途中の記録が壊れていることを表す例外。
///
/// 保存領域を開く処理の中だけで使い、利用者へは送出しません。
class _CorruptedBoxException implements Exception {
  /// 例外を生成します。
  ///
  /// [cause] 破損と判定した元の例外やエラー。
  const _CorruptedBoxException(this.cause);

  /// 破損と判定した元の例外やエラー。
  final Object cause;

  @override
  String toString() => 'CorruptedBoxException: $cause';
}

/// キャッシュ事前更新の進捗を通知するコールバック関数。
typedef WarmupProgressCallback = void Function(int completed, int total);

/// キャッシュ事前更新でエラーが発生した際に呼ばれるコールバック関数。
typedef WarmupErrorCallback = void Function(String path, String error);

const String _encryptedCookieBoxName = 'proxy_cookies_secure';

const String _legacyCookieBoxName = 'proxy_cookies';
const String _portPreferenceBoxName = 'proxy_port_preferences';

/// WebStorage の写しを暗号化して保存する Box 名。
const String _encryptedWebStorageBoxName = 'proxy_web_storage_secure';

/// 暗号化する前の WebStorage の写しの Box 名（移行元。0.25.0 まで）。
const String _legacyWebStorageBoxName = 'proxy_web_storage';

/// WebStorage の写しを保存する Box のキー。
const String _webStorageSnapshotKey = 'snapshot';

/// WebStorage の写しを受け渡す内部エンドポイントのパス。
const String _webStorageBridgePath = '/__offline_web_proxy/web_storage';

/// 保存領域の暗号化鍵から、べき等性キーの Box のキーを作る鍵を導出するときの値。
const String _idempotencyKeyHmacLabel = 'offline_web_proxy.idempotency_key';

/// べき等性キーの Box で、HMAC から作ったキーに付ける接頭辞。
///
/// 0.25.0 以前の形式（生のキーか `sha256:` で始まる値）と見分けるために使う。
const String _idempotencyHiveKeyPrefix = 'h1:';

/// 復旧 API が Box を照合し直すときの、Box ごとの時間の上限。
///
/// 起動時の照合（[_defaultStorageVerificationTimeLimit]）より長く待つが、
/// 異常に大きなファイルで復旧 API が戻らなくならないよう上限を設ける。
const Duration _defaultRecoveryVerificationTimeLimit = Duration(minutes: 2);

/// 送信済みのべき等性キーを記録する Box 名。
const String _idempotencyBoxName = 'proxy_idempotency';

/// 開けなかった Box のファイルを削除する試行の上限回数。
const int _failedOpenDeleteAttempts = 20;

/// 開けなかった Box のファイルの削除を繰り返す間隔。
const Duration _failedOpenDeleteRetryDelay = Duration(milliseconds: 50);
const String _cookieEncryptionKeyStorageKey =
    'offline_web_proxy.cookie_box_encryption_key';
const int _cookieEncryptionKeyLength = 32;

/// 暗号化して保存するキューの Box 名。
const String _encryptedQueueBoxName = 'proxy_queue_secure';

/// 暗号化して保存する隔離の Box 名。
const String _encryptedQuarantineBoxName = 'proxy_quarantined_requests_secure';

/// 暗号化して保存するドロップ履歴の Box 名。
const String _encryptedDroppedRequestBoxName = 'proxy_dropped_requests_secure';

/// 鍵と照合する暗号化 Box の一覧。
const Map<ProxyStorageBox, String> _encryptedBoxNames = {
  ProxyStorageBox.cookies: _encryptedCookieBoxName,
  ProxyStorageBox.queue: _encryptedQueueBoxName,
  ProxyStorageBox.quarantine: _encryptedQuarantineBoxName,
  ProxyStorageBox.droppedRequests: _encryptedDroppedRequestBoxName,
};

/// 起動時の照合で、走査を打ち切る時間の上限。
/// 異常な場合の安全装置で、判定が端末の速さで変わらないようバイト数では打ち切らない。
const Duration _defaultStorageVerificationTimeLimit = Duration(seconds: 10);

/// 中身のある暗号化 Box があり鍵を読めない場合に、読み直す間隔。
const Duration _defaultKeyRereadInterval = Duration(milliseconds: 500);

/// 中身のある暗号化 Box があり鍵を読めない場合に、読み直す回数。
const int _defaultKeyRereadAttempts = 3;

/// 移行元の旧平文 Box の一覧。移行する順に並べる。
const Map<ProxyStorageBox, String> _legacyBoxNames = {
  ProxyStorageBox.queue: _legacyQueueBoxName,
  ProxyStorageBox.quarantine: _legacyQuarantinedRequestBoxName,
  ProxyStorageBox.droppedRequests: _legacyDroppedRequestBoxName,
};

/// 鍵を生成したインスタンスで、旧平文 Box の移行を遅らせる時間。
///
/// Android の secure storage はメモリ上の値を先に更新し、ディスクへは非同期に
/// 書くため、同じプロセスで読み直しても書き込みの確認にならない。保証できるのは
/// この待ち時間だけ。
const Duration _defaultDeferredMigrationDelay = Duration(seconds: 30);

/// キュー消化・隔離・ドロップ履歴の排他を取得するまでの上限時間。
const Duration _defaultStorageLockTimeout = Duration(seconds: 30);

/// 機密情報としてマスクするヘッダ名（小文字にし `_` を `-` にそろえた形）。
const Set<String> _sensitiveHeaderNames = {
  'cookie',
  'authorization',
  'proxy-authorization',
};

/// 名前に含まれていれば、機密情報としてマスクするヘッダ名の一部。
const List<String> _sensitiveHeaderNameFragments = [
  'auth',
  'token',
  'secret',
  'session',
  'csrf',
  'xsrf',
  'key',
  'pass',
  'credential',
  'signature',
  'jwt',
  'cookie',
];

/// マスクしたヘッダの値。
const String _maskedHeaderValue = '***';

/// 一覧を組み立てるときに、UI の isolate へ処理を譲る件数の間隔。
const int _storedEntryYieldInterval = 50;

/// 隔離の件数または合計バイト数の上限により、ドロップ履歴へ移したときの理由。
const String _quarantineLimitDropReason = 'quarantine_limit';

/// 隔離の保持期間を過ぎたため、ドロップ履歴へ移したときの理由。
const String _quarantineExpiredDropReason = 'quarantine_expired';

/// 1 件で隔離の合計バイト数の上限を超えたため、隔離せずに記録したときの理由。
const String _quarantineTooLargeDropReason = 'quarantine_too_large';

/// キューからの再送で、4xx でも取り除かずに再試行する状態コード。
///
/// 408（Request Timeout）と 429（Too Many Requests）は一時的な状態を表し、
/// 時間をおいて送り直せば通る見込みがあるため。
const Set<int> _retryableClientErrorStatusCodes = {
  HttpStatus.requestTimeout,
  HttpStatus.tooManyRequests,
};

/// キューからの再送で、`Retry-After` に従って待つ時間の上限。
///
/// 異常に大きな値でキューが止まり続けないようにするため。
const Duration _maxRetryAfter = Duration(hours: 1);

/// キューを一時停止させた要求を [OfflineWebProxy.skipPausedRequest] で
/// 取り除いたときの理由。
const String _authenticationRequiredDropReason = 'authentication_required';

/// [ProxyConfig.quarantineResponseBodyMaxBytes] に指定できる上限。
const int _maxQuarantineResponseBodyBytes = 64 * 1024;

/// [ProxyConfig.maxRequestBodyBytes] に指定できる下限。
const int _minRequestBodyBytesLimit = 1024;

/// [ProxyConfig.maxRequestBodyBytes] に指定できる上限（256 MiB）。
const int _maxRequestBodyBytesLimit = 256 * 1024 * 1024;

/// [ProxyConfig.queueMaxCount] に指定できる下限。
const int _minQueueMaxCount = 1;

/// [ProxyConfig.queueMaxCount] に指定できる上限。
const int _maxQueueMaxCount = 100000;

/// [ProxyConfig.queueMaxBytes] に指定できる下限（1 MiB）。
const int _minQueueMaxBytes = 1024 * 1024;

/// [ProxyConfig.queueMaxBytes] に指定できる上限（1 GiB）。
const int _maxQueueMaxBytes = 1024 * 1024 * 1024;

/// 要求本文が上限を超えた後に、`413` を届けるために読み捨てる量の上限（16 MiB）。
///
/// 読み残しがあるまま接続を閉じるとクライアントへ RST が届き、応答を
/// 受け取れないため、この量までは保持せずに読み捨ててから応答します。
/// 際限なく読み続けないよう、超えた場合は読むのをやめて接続を閉じます。
const int _maxDiscardedRequestBodyBytes = 16 * 1024 * 1024;

/// WebStorage の受け渡しで受け付ける本文の上限（5 MiB）。
///
/// [ProxyConfig.maxRequestBodyBytes] の方が小さい場合はそちらを使います。
const int _maxWebStorageBodyBytes = 5 * 1024 * 1024;

/// 隔離に残す応答本文の先頭を作るために、gzip の応答を読み取る上限。
///
/// gzip は途中までのバイト列を解凍しても末尾を検証できないため、本文全体を
/// 読み取ってから解凍する。断られた応答の本文は小さいため、超える場合は残さない。
const int _maxCompressedPreviewSourceBytes = 256 * 1024;

/// 持ち主が現在の持ち主と違うため、送らずにキューから取り除いたときの理由。
const String _ownerChangedDropReason = 'owner_changed';

/// 保存した送信先の origin が現在の設定と違うため、送らずにキューから
/// 取り除いたときの理由。
const String _originChangedDropReason = 'origin_changed';

/// キューデータで、要求の内容（メソッド、URL、本文）の SHA-256 を持つ項目名。
///
/// 画面が同じべき等性キーで別の内容を送った場合を見分けるために使う。
const String _requestFingerprintField = 'requestFingerprint';

/// キューデータで、受け付けたときの持ち主（HMAC）を持つ項目名。
const String _queueOwnerField = 'queueOwner';

/// ポート設定 Box で、現在の持ち主を保存するキー。
///
/// ポートのキー（`host:` で始まる値から作る）と重ならない値にする。
const String _queueOwnerStorageKey = 'queue_owner';

/// 保存領域の暗号化鍵から、持ち主の HMAC に使う鍵を作るときの値。
const String _queueOwnerHmacLabel = 'offline_web_proxy.queue_owner_key';

/// 保存した持ち主がどの鍵で作ったものかを確かめるための値の元。
const String _queueOwnerKeyIdLabel = 'offline_web_proxy.queue_owner_key_id';

/// 保存領域の暗号化鍵から、持ち主の記録の改ざんを検出する鍵を作るときの値。
const String _queueOwnerTagLabel = 'offline_web_proxy.queue_owner_record_tag';

/// ポート設定 Box で、持ち主の記録にタグを付けて保存したことを示すキー。
///
/// タグの無い 0.25.0 の記録を受け入れるのを 1 回に限るために使う。
const String _queueOwnerTaggedMarkerKey = 'queue_owner_tagged';

/// 判定関数が例外を投げたときに、正体の分からない持ち主へ付ける値の接頭辞。
///
/// HMAC（16 進数の文字列）と重ならないよう、`:` を含める。
const String _unresolvedQueueOwnerPrefix = 'unresolved:';

/// 応答キャッシュで、持ち主がまだ無い間に保存した利用者ごとの応答に付ける
/// 持ち主のタグ。
///
/// HMAC（16 進数の文字列）とも [_unresolvedQueueOwnerPrefix] で始まる値とも
/// 重ならない。持ち主がまだ無い間だけ返し、持ち主が決まった後や正体の
/// 分からない持ち主になった後は返さない。
const String _noOwnerCacheTag = 'none';

/// 暗号化する前のキューの Box 名（移行元）。
const String _legacyQueueBoxName = 'proxy_queue';

/// 暗号化する前のドロップ履歴の Box 名（移行元）。
const String _legacyDroppedRequestBoxName = 'proxy_dropped_requests';

/// 暗号化する前の隔離の Box 名（移行元）。
const String _legacyQuarantinedRequestBoxName = 'proxy_quarantined_requests';
const Set<String> _loopbackHosts = {'127.0.0.1', 'localhost'};
const String _defaultHealthCheckPath = '/__offline_web_proxy/health';
const String _defaultStatusPath = '/__offline_web_proxy/status';

/// 管理エンドポイントのパス接頭辞。
/// proxy が予約している名前空間の下に固定し、業務ルートと衝突させない。
const String _adminPathPrefix = '/__offline_web_proxy/admin';

/// `, ` で連結した `Set-Cookie` を Cookie ごとに分ける区切り。
///
/// `Expires=Wed, 21 Oct 2015 ...` の `,` で分けないよう、直後が
/// `名前=` で始まる `,` だけを区切りとして扱う。
final RegExp _joinedSetCookieSeparator = RegExp(r',\s*(?=[^;,=\s]+=)');

/// 隔離を再送する管理エンドポイントのパス。
///
/// shelf_router の `<id>` と同じく、`/` を含まない 1 セグメントに一致させる。
final RegExp _adminQuarantineRetryPathPattern =
    RegExp('^${RegExp.escape(_adminPathPrefix)}/quarantine/[^/]+/retry\$');

/// 隔離の 1 件を指す管理エンドポイントのパス。
final RegExp _adminQuarantineItemPathPattern =
    RegExp('^${RegExp.escape(_adminPathPrefix)}/quarantine/[^/]+\$');

/// 別 origin の資源を中継するパスの接頭辞。
/// proxy が予約している名前空間の下に固定し、業務ルートと衝突させない。
const String _mirroredOriginPathPrefix = '/__offline_web_proxy/ext';
const String _defaultLoopbackHost = '127.0.0.1';

/// 復旧の連続失敗時に挟む待機秒数。末尾の値は以降も維持されます。
const List<int> _recoveryBackoffSeconds = [0, 1, 2, 5, 10];

/// 設定が読み込めない場合に使う既定のべき等性キーのヘッダ名。
const String _defaultIdempotencyHeaderName = 'Idempotency-Key';

/// 設定が読み込めない場合に使う既定のべき等性キーの保持期間。
const Duration _defaultIdempotencyRetention = Duration(hours: 24);

/// 設定が読み込めない場合に使う既定の受付時刻ヘッダ名。
const String _defaultAcceptedAtHeaderName = 'X-Offline-Accepted-At';

/// 設定が読み込めない場合に使う既定の再送ヘッダ名。
const String _defaultReplayHeaderName = 'X-Offline-Replay';

/// 上流へ圧縮を求める場合に送る `Accept-Encoding` の値。
///
/// dart:io で解凍できる方式に限る。deflate は zlib 形式と生の deflate が
/// 混在して判別の手間に見合わず、brotli は解凍できないため求めない。
const String _compressedAcceptEncoding = 'gzip';

/// 上流の gzip を解凍するときの、解凍後の大きさの上限。
///
/// 解凍すると大きく膨らむ本文で、メモリを使い尽くさないための安全装置。
/// 超えた本文は解凍に失敗した場合と同じく、そのまま返して保存しない。
const int _maxDecompressedBodyBytes = 64 * 1024 * 1024;

/// gzip を解凍するときに、解凍器へ一度に渡す大きさ。
///
/// 上限を超えたことを早めに検知できるよう、本文を分けて渡す。
const int _gzipDecodeChunkBytes = 64 * 1024;

/// [ProxyConfig.cacheMaxSize] を超えたときに、合計を下げる先の上限に対する割合。
///
/// 上限ちょうどまでしか下げないと、上限に張り付いたまま保存のたびに全件を
/// 並べ替えて削除することになるため、少し余裕を残す。
const double _cacheEvictionTargetRatio = 0.9;

/// 保持するキュー再送結果の件数。
/// 監視用の直近確認が目的のため、上限を設けてメモリ使用量を抑える。
const int _recentResendResultCapacity = 20;

/// 状態通知で、要求の状態を照会するべき等性キーのクエリ名。
const String _statusIdempotencyKeyParameter = 'idempotencyKey';

/// 状態通知で、1 回に照会できるべき等性キーの件数の上限。
const int _maxStatusIdempotencyKeys = 50;

/// 状態通知で照会できるべき等性キーの長さの上限。
const int _maxStatusIdempotencyKeyLength = 200;

/// 設定が読み込めない場合に使う既定のキュー投入応答。
const ProxyResponseConfig _defaultQueuedResponse = ProxyResponseConfig(
  statusCode: 202,
  contentType: 'application/json; charset=utf-8',
  body: '{"queued":true}',
);

/// 設定が読み込めない場合に使う既定のオフライン時キャッシュミス応答。
const ProxyResponseConfig _defaultOfflineMissResponse = ProxyResponseConfig(
  statusCode: 504,
  contentType: 'application/json; charset=utf-8',
  body: '{"offline":true}',
);

/// 設定が読み込めない場合に使う既定の接続タイムアウト。
const Duration _defaultConnectTimeout = Duration(seconds: 5);

/// 設定が読み込めない場合に使う既定のリクエスト全体の締め切り。
const Duration _defaultRequestTimeout = Duration(seconds: 20);

/// 設定が読み込めない場合に使う既定の要求本文の上限（10 MiB）。
const int _defaultMaxRequestBodyBytes = 10 * 1024 * 1024;

/// 設定が読み込めない場合に使う既定のキューの件数の上限。
const int _defaultQueueMaxCount = 1000;

/// 設定が読み込めない場合に使う既定のキューの合計サイズの上限（50 MiB）。
const int _defaultQueueMaxBytes = 50 * 1024 * 1024;

/// 代替ページが状態通知を読む間隔の既定値。
const Duration _defaultAutoReloadPollInterval = Duration(seconds: 3);

/// 代替ページが再送の完了を待つ上限時間の既定値。
const Duration _defaultAutoReloadQueueWaitTimeout = Duration(seconds: 10);

/// 上流の復帰確認で使う既定のバックオフ秒数。
/// 設定が空の場合のフォールバックとして使用します。
const List<int> _defaultUpstreamProbeBackoffSeconds = [1, 2, 5, 10, 30];

/// 起動時に接続状態の取得を待つ上限時間。
/// プラットフォーム応答が遅い場合でも起動を止めないために設けています。
const Duration _initialConnectivityTimeout = Duration(milliseconds: 500);

/// 上流断を検知済みのためウォームアップを試行しなかった場合のメッセージ。
const String _upstreamUnreachableWarmupMessage = '上流へ到達できないため取得しませんでした';

/// 保存領域のキーに使うタイムスタンプの桁数。
/// マイクロ秒値をゼロ埋めし、辞書順と時系列順を一致させます。
const int _storageKeyTimestampDigits = 19;

/// 保存領域のキーに使う連番の桁数。
/// 同一マイクロ秒内で採番するため、この桁数を超えることは実質ありません。
const int _storageKeySequenceDigits = 6;

const Set<int> _redirectStatusCodes = {
  HttpStatus.movedPermanently,
  HttpStatus.found,
  HttpStatus.seeOther,
  HttpStatus.temporaryRedirect,
  HttpStatus.permanentRedirect,
};

/// ウォームアップで参照資源を抽出する対象タグ。
/// 実行時に組み立てられる URL には届かないため、最善努力の抽出に留める。
final RegExp _referenceTagPattern = RegExp(
  r'<\s*(script|link|img)\b([^>]*)>',
  caseSensitive: false,
);

/// `<link>` の `rel` を取り出す正規表現。
final RegExp _linkRelPattern = RegExp(
  '''\\brel\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'>]+))''',
  caseSensitive: false,
);

/// ウォームアップ対象として扱う `<link>` の `rel` 値。
const Set<String> _resourceLinkRelations = {
  'stylesheet',
  'preload',
  'prefetch',
  'icon',
  'shortcut',
  'apple-touch-icon',
  'apple-touch-icon-precomposed',
  'manifest',
};

/// 参照資源のタグ属性から URL を取り出す正規表現。
final RegExp _referenceUrlPattern = RegExp(
  '''\\b(?:src|href)\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'>]+))''',
  caseSensitive: false,
);

/// CSS 内の参照 URL を取り出す正規表現。
///
/// `url()` の値を 1〜3 番目、`@import` の文字列を 4〜5 番目のグループで
/// 捕捉します。コメントとそれ以外の文字列リテラルも同じ正規表現で照合し、
/// URL のグループを持たない一致として読み飛ばします。コメント内の URL を
/// 対象から外し、`content: "/*"` のような文字列をコメントの開始と
/// 誤らないようにするためです。
final RegExp _cssReferencePattern = RegExp(
  r'''/\*[\s\S]*?\*/'''
  r'''|\burl\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]*))\s*\)'''
  r'''|@import\s*(?:"([^"]*)"|'([^']*)')'''
  r'''|"(?:\\[\s\S]|[^"\\\n])*"'''
  r"""|'(?:\\[\s\S]|[^'\\\n])*'""",
  caseSensitive: false,
);

/// URL の先頭のスキーム（`https:` など）に一致する正規表現。
final RegExp _urlSchemePattern = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*:');

/// HTML の `<style>` 要素を開始タグ、本文、終了タグに分けて取り出す正規表現。
final RegExp _styleElementPattern = RegExp(
  r'(<\s*style\b[^>]*>)([\s\S]*?)(<\s*/\s*style\s*>)',
  caseSensitive: false,
);

/// ウォームアップで参照を辿る最大の段数。
///
/// HTML → CSS → `@import` した CSS → フォントのように CSS は入れ子になり得る
/// ため複数段を辿ります。参照ごとに異なる URL を返すサーバで取得が
/// 終わらなくならないよう、段数に上限を設けます。
const int _maxWarmupReferenceDepth = 4;

const List<String> _staticResourceAssetPrefixes = [
  'assets/static/',
  'packages/offline_web_proxy/assets/static/',
];

/// Flutter WebView内で動作するオフライン対応ローカルプロキシサーバ。
/// WebViewからのリクエストを横取りし、ネットワーク接続状態に基づいて
/// インテリジェントに処理を行うローカルHTTPサーバを作成します。
///
/// * **オンラインモード**: リクエストを上流サーバに転送し、レスポンスをキャッシュ
/// * **オフラインモード**: キャッシュから配信、または更新リクエストをキューに保存
/// * **復旧モード**: 接続復帰時にキューされたリクエストを自動的に消化
///
/// ## 使用例
///
/// ```dart
/// final proxy = OfflineWebProxy();
///
/// // プロキシの設定
/// final config = ProxyConfig(
///   origin: 'https://api.example.com',
///   cacheMaxSize: 100 * 1024 * 1024, // 100MBキャッシュ
///   connectTimeout: Duration(seconds: 5),
/// );
///
/// // サーバを起動
/// final port = await proxy.start(config: config);
///
/// // requireAccessToken は既定で有効のため、WebView がページを読み込む前に
/// // 起動ごとの秘密値を proxy の origin へ Cookie として置く（webview_flutter）
/// await WebViewCookieManager().setCookie(
///   WebViewCookie(
///     name: OfflineWebProxy.accessTokenCookieName,
///     value: proxy.accessToken!,
///     domain: proxy.baseUri!.host,
///   ),
/// );
///
/// // WebViewで使用
/// webViewController.loadUrl('http://127.0.0.1:$port');
///
/// // イベントを監視
/// proxy.events.listen((event) {
///   if (event.type == ProxyEventType.cacheHit) {
///     print('Cache hit: ${event.url}');
///   }
/// });
///
/// // 統計情報を取得
/// final stats = await proxy.getStats();
/// print('Hit rate: ${stats.cacheHitRate}');
///
/// // クリーンアップ
/// await proxy.stop();
/// ```
///
/// ## スレッドセーフティ
///
/// このクラスは並行操作に対してスレッドセーフです。キャッシュ操作は
/// mutexロックを使用してシリアライズされ、データの一貫性が保証されます。
///
/// ## セキュリティ
///
/// * サーバはループバックのみにバインド（[ProxyConfig.host] はループバック
///   アドレスか `localhost` に制限。外部アクセス不可）
/// * `Host` ヘッダが proxy 自身（ホスト名と稼働中のポート）を指さない要求は
///   `403` で拒否する（DNS rebinding 対策）
/// * 端末内の別アプリからの要求は、[accessToken] を持たないものを既定で
///   拒否する（[ProxyConfig.requireAccessToken]）
/// * CORS ヘッダは既定で付けず、付ける場合も
///   [ProxyConfig.corsAllowedOrigins] の origin だけに返す
/// * Cookieは永続化前にAES-256で暗号化
/// * 機密ヘッダはログ内でマスク
/// * 静的アセットに対するパストラバーサル攻撃を防止
///
/// 参照:
/// * [ProxyConfig] 設定オプション
/// * [ProxyStats] 監視機能
/// * [ProxyEvent] リアルタイムイベントストリーミング
class OfflineWebProxy {
  /// [accessToken] を WebView から受け取る Cookie の名前。
  ///
  /// [ProxyConfig.requireAccessToken] が有効な場合（既定）、利用側はネイティブの
  /// Cookie 管理（Android の `CookieManager` など）で、この名前の HttpOnly
  /// Cookie を proxy の origin（[baseUri]）へ置きます。proxy が予約している
  /// 名前のため、上流へは転送しません。
  static const String accessTokenCookieName = '__offline_web_proxy_token';

  /// [accessToken] を受け取るリクエストヘッダの名前。
  ///
  /// `fetch` などヘッダを付けられる呼び出し向けに、Cookie と同じ値を
  /// このヘッダでも受け付けます。proxy が予約している名前のため、上流へは
  /// 転送しません。
  static const String accessTokenHeaderName = 'X-Offline-Web-Proxy-Token';

  /// 内部HTTPサーバのインスタンス。
  HttpServer? _server;

  /// 起動ごとに生成する秘密値。停止中は `null`。
  String? _accessToken;

  /// プロキシサーバの設定。
  ProxyConfig? _config;

  /// プロキシサーバの動作状態。
  bool _isRunning = false;

  /// プロキシサーバの開始日時。
  DateTime? _startedAt;

  /// 総リクエスト数（統計用）。
  int _totalRequests = 0;

  /// キャッシュヒット数（統計用）。
  int _cacheHits = 0;

  /// キャッシュミス数（統計用）。
  int _cacheMisses = 0;

  /// プロキシイベントの配信用ストリームコントローラ。
  StreamController<ProxyEvent> _eventController =
      StreamController<ProxyEvent>.broadcast();

  /// ネットワーク接続状態の監視用サブスクリプション。
  /// ライブラリのバージョンによって `ConnectivityResult` または `List<ConnectivityResult>` を返す場合があるため
  /// 汎用的に受け取れるよう `dynamic` 型にしています。
  late StreamSubscription<dynamic> _connectivitySubscription;

  /// 現在のオンライン状態。
  bool _isOnline = true;

  /// 現在のオンライン判定の根拠。
  OnlineDecisionSource _onlineDecisionSource = OnlineDecisionSource.initial;

  /// 接続状態の変化イベントを受信済みかを示すフラグ。
  /// 起動時の初期化が、より新しい変化イベントを上書きしないようにするために使う。
  bool _hasReceivedConnectivityEvent = false;

  /// 上流到達性のサーキットブレーカ状態。
  UpstreamCircuitState _upstreamCircuitState = UpstreamCircuitState.closed;

  /// 上流へ到達できなかった連続回数。上流が応答した時点で 0 に戻す。
  /// 復帰確認の失敗は含めず、転送を試みたリクエストの失敗だけを数える。
  int _consecutiveUpstreamFailures = 0;

  /// 最後に上流へ到達できた日時。未到達の場合は `null`。
  DateTime? _lastUpstreamSuccessAt;

  /// 上流の復帰確認を予約するタイマー。
  Timer? _upstreamProbeTimer;

  /// 復帰確認の連続失敗回数。バックオフ段階の決定に使う。
  int _upstreamProbeAttempts = 0;

  /// キュー消化が実行中かを示すフラグ（重複実行防止）。
  bool _isDrainingQueue = false;

  /// キューの送信を一時停止している理由。一時停止していない場合は `null`。
  ///
  /// 永続化せず、起動と停止のたびに解除する。
  QueuePauseReason? _queuePauseReason;

  /// 上流が 429 を返したため、キュー全体の送信を控える期限。
  ///
  /// 控えていない場合は `null`。永続化せず、起動と停止のたびに解除する。
  DateTime? _queueHoldUntil;

  /// キューを一時停止させた要求のキュー上のキー。一時停止していない場合は `null`。
  Object? _pausedQueueKey;

  /// キューを一時停止させた応答のステータスコード。一時停止していない場合は `null`。
  int? _pausedStatusCode;

  /// 再開の契機（ログインの成功と [resumeQueue] の呼び出し）が起きた回数。
  ///
  /// 送信を始めた後にログインが成功した場合、その要求は古いセッションで
  /// 送っているため、認証が必要との応答でも一時停止しない。送信の前後で
  /// この値を比べて判定する。
  int _authResumeGeneration = 0;

  /// 現在の持ち主（[ProxyConfig.queueOwnerResolver] が返した識別子の HMAC）。
  ///
  /// 分からない場合は `null`。判定関数が例外を投げた場合は、
  /// [_unresolvedQueueOwnerPrefix] で始まる値になる。ポート設定 Box に
  /// 保存し、段階 1 で読み込む。
  String? _currentQueueOwner;

  /// 転送中のログインの数。
  ///
  /// 0 より大きい間は、キューから新しく送らない。ログインの応答の Cookie で、
  /// 持ち主を決める前に送らないようにするため。
  int _queueOwnerGateCount = 0;

  /// ログインの転送を始めた回数。
  ///
  /// 再送を始めた後にログインが始まったかを、本文を送る直前に判定する。
  int _queueOwnerGateGeneration = 0;

  /// ログインの応答の Cookie の保存から持ち主の決定・保存までと、
  /// [restoreCookies] の同じ処理を 1 件ずつ行うためのロック。
  ///
  /// 並行したログインでも、応答が届いた順に Cookie と持ち主がそろって
  /// 確定するようにする。
  final AsyncLock _queueOwnerLock = AsyncLock();

  /// ログインの順番待ち（[_queueOwnerLock]）を取得できずに、ロックの外で
  /// Cookie を書いた回数。
  ///
  /// ロックを持っている側は入るときに控え、持ち主を決める前と再開する前に
  /// 比べる。変わっていれば Cookie Jar と持ち主が別の利用者になり得るため、
  /// 持ち主を決めずに一時停止する。
  int _outOfLockCookieWriteGeneration = 0;

  /// [clearCookies] と [restoreCookies] で Cookie Jar を作り直し始めた回数。
  ///
  /// キューから送った要求の応答の `Set-Cookie` を保存する前に、送信を
  /// 始めたときの値と比べる。変わっていれば、作り直す前のセッションの
  /// Cookie のため保存しない。
  int _cookieJarResetGeneration = 0;

  /// [stop] を呼んだ回数。
  ///
  /// キューから送った要求の応答の `Set-Cookie` を保存する前に、送信を
  /// 始めたときの値と比べる。変わっていれば、停止の後に起動し直していても
  /// 保存しない。閉じた保存領域を開き直して書かないため。
  int _stopGeneration = 0;

  /// 段階 1 で読み込んだ持ち主の記録が信頼できなかったかどうか。
  ///
  /// タグが合わない場合などに `true` にし、[start] で
  /// [QueuePauseReason.ownerUnresolved] の一時停止に変える。
  bool _queueOwnerRecordUntrusted = false;

  /// 上流サーバへのリクエスト用HTTPクライアント（dart:io）。
  HttpClient? _httpClient;

  /// バックグラウンドタスク用タイマー（stop()で確実に停止する）。
  Timer? _queueDrainTimer;
  Timer? _cachePurgeTimer;

  /// 応答キャッシュ（メタデータの Box と本文の LazyBox の組）。
  ///
  /// 暗号化する場合も、鍵の照合（[_encryptedBoxNames]）には含めません。
  /// 鍵と合わない場合は、上流から取り直せるため空にして続けます。
  ResponseCacheStore? _cacheStore;

  /// 応答キャッシュを開く処理。`start()` が始め、`start()` の完了を待たずに
  /// 裏で進めます。起動していない場合は `null` です。
  ///
  /// 開けなかった場合も例外を送出せずに完了します（[_openCacheInBackground]）。
  Future<void>? _cacheOpening;

  /// 応答キャッシュを開く処理が終わったかどうか。
  ///
  /// [_cacheOpeningGeneration] が一致する処理だけが立てます。
  bool _cacheOpeningDone = false;

  /// 応答キャッシュを開く処理の世代。`start()` のたびに 1 増やします。
  ///
  /// 前の起動の開く処理が遅れて終わっても、今の起動の状態を変えないために
  /// 使います。
  int _cacheOpeningGeneration = 0;

  /// 応答キャッシュを開く処理（移行を含む）を打ち切るよう求めているかどうか。
  ///
  /// 起動に失敗した場合に立てます。停止は [_isStopping] で判定します。
  bool _abortCacheOpening = false;

  /// 応答キャッシュを開く処理が新たに開いた Box。
  ///
  /// 起動に失敗した場合に、別のインスタンスが開いていた Box を閉じずに、
  /// この処理が開いた Box だけを閉じるために使います。
  List<BoxBase> _cacheOpenedBoxes = const [];

  /// 応答キャッシュの本文の大きさの合計。分からない場合は `null`。
  ///
  /// 保存のたびに全件を数え直さないよう、[_cacheWriteLock] の中で増減させて
  /// 持ちます。`null` の場合は、次に必要になったときに数え直します。
  int? _cacheTotalBytes;

  /// 応答キャッシュへの書き込みと削除を直列化するロック。
  ///
  /// 保存と削除が互いの途中に割り込むと、合計の控えがずれたり、保存した
  /// ばかりの記録を上限の処理が消したりするため、1 つずつ実行します。
  final AsyncLock _cacheWriteLock = AsyncLock();

  /// 応答キャッシュを開いている間に届き、開き終わってから保存する応答。
  ///
  /// キーはキャッシュキーです。同じキーの応答が続けて届いた場合は、新しい方
  /// だけを残します。開き終わると [_flushPendingCacheWrites] が保存します。
  /// `stop()`・起動の失敗・開けなかった場合は捨てます。`clearCache()` などの
  /// キャッシュの API は、捨てずに保存し終わるのを待ってから実行します。
  final Map<String, _PendingCacheWrite> _pendingCacheWrites = {};

  /// [_pendingCacheWrites] の本文の大きさの合計（バイト）。
  int _pendingCacheWriteBytes = 0;

  /// 保存を待つ応答を、開き終わってから保存する処理。無い場合は `null`。
  Future<void>? _pendingCacheFlush;

  /// [_pendingCacheWrites] に置ける本文の大きさの合計の上限（バイト）。
  ///
  /// 開き終わるまで本文をメモリに置くため、溜まりすぎないよう上限を設けます。
  /// 超える応答は保存しません（[ProxyEventType.cacheSkipped]、
  /// `reason: cacheOpening`）。
  static const int _maxPendingCacheWriteBytes = 16 * 1024 * 1024;

  /// キューデータの永続化ボックス。
  Box? _queueBox;

  /// キュー項目ごとの大きさ（URL・ヘッダの名前と値の UTF-8 長と本文の長さ）の控え。
  ///
  /// キーはキューの Box のキーです。件数と合計は Box を正とし、判定のたびに
  /// Box のキーと突き合わせて、控えに無いキーは Box の値から数え、Box に無い
  /// キーは控えから外します（[_measureQueueUsage]）。そのため、キューから
  /// 取り除くどの経路（再送の成功、隔離、ドロップ、持ち主の変更、復旧など）でも、
  /// 控えを個別に直さずに合計がずれません。
  final Map<String, int> _queueEntryBytes = <String, int>{};

  /// [_queueEntryBytes] が数えた暗号化キューの Box。
  ///
  /// 停止・起動や復旧で Box が開き直された場合に控えを捨てるために持ちます。
  Box? _queueEntryBytesBox;

  /// [_queueEntryBytes] が数えた、移行を待っている旧平文キューの Box。
  Box? _queueEntryBytesLegacyBox;

  /// キューへの投入で、上限の判定から保存までを 1 件ずつ行うためのロック。
  ///
  /// 同時に届いた要求がそれぞれ空きを見て保存し、上限を超えないようにします。
  /// キューの Box は同じプロセスのインスタンス間で共有されるため、
  /// インスタンス間で共有します。他の保存領域のロックと同じく 30 秒以内に
  /// 取得できない場合は、保存領域を使えない場合と同じく保存しません。
  static final AsyncLock _queueEnqueueLock = AsyncLock();

  /// Cookieデータの永続化ボックス。
  Box? _cookieBox;

  /// 直前に成功したバインドポートの永続化ボックス。
  Box? _portPreferenceBox;

  /// WebStorage 継承データの永続化ボックス。
  Box? _webStorageBox;

  /// べき等性キーの永続化ボックス。
  Box? _idempotencyBox;

  /// ドロップされたリクエスト履歴の永続化ボックス。
  Box? _droppedRequestBox;

  /// 上流に拒否されたリクエストの隔離領域。
  Box? _quarantinedRequestBox;

  /// べき等性キーの生成に使う乱数生成器。
  final Random _idempotencyKeyRandom = Random.secure();

  /// 未確認のドロップ履歴の件数。
  /// `getStats()` のたびに履歴を全走査しないよう保持し、更新時に破棄する。
  int? _unacknowledgedDroppedCount;

  /// 起動時に構築した静的リソースの proxy URL と asset key の対応表。
  final Map<String, String> _staticResourceAssetMap = {};

  /// 起動時に構築した、`no-store` を無視して保存するパスのパターン一覧。
  /// リクエストのたびに正規表現を組み立てないよう保持する。
  List<PathPattern> _forceCachePatterns = const [];

  /// 起動時に構築した、一時停止したキューを再開させるログインのパスの
  /// パターン一覧（[ProxyConfig.authResumePaths]）。
  List<PathPattern> _authResumePatterns = const [];

  /// 起動時に構築した、キューへ入れない更新系リクエストの規則一覧。
  List<({PathPattern pattern, QueueExcludeRule rule})> _queueExcludeRules =
      const [];

  /// 起動時に構築した、`Host` ヘッダとして受け付けるホスト名の一覧。
  /// [ProxyConfig.host]、`127.0.0.1`、`localhost`、`[::1]` を小文字で持つ。
  /// IPv6 アドレスは角括弧で囲んだ形で持つ。
  Set<String> _allowedHostNames = const {};

  /// 起動時に構築した、proxy 経由で中継する別 origin の一覧。
  /// scheme と host は小文字化し、既定ポートは省いた形で保持する。
  List<Uri> _mirroredOrigins = const [];

  /// 起動時に構築した、CORS ヘッダを返す origin の一覧
  /// （[ProxyConfig.corsAllowedOrigins]）。scheme と host は小文字化し、
  /// 既定ポートは省いた形で保持する。`'*'` 指定時は空。
  Set<Uri> _corsAllowedOrigins = const {};

  /// [ProxyConfig.corsAllowedOrigins] が `'*'` のみで、全 origin へ
  /// `Access-Control-Allow-Origin: *` を返すかどうか。
  bool _corsAllowsAnyOrigin = false;

  /// 直近のキュー再送結果。古いものから捨てる。
  /// 監視用のため永続化はせず、アプリのプロセスが終了すると失われる。
  final Queue<QueueResendResult> _recentResendResults =
      Queue<QueueResendResult>();

  /// asset key ごとに算出した静的リソースの `ETag`。
  /// 同梱アセットはプロセス実行中に変化しないため、要求のたびに
  /// 全バイトをハッシュし直さないよう保持する。
  final Map<String, String> _staticResourceEntityTags = {};

  /// 上流サーバへの同時接続数を制限するセマフォ。
  /// WebView が短時間に多数のリクエストを投げた場合にネイティブ側のソケット枯渇を防ぐ。
  final Semaphore _upstreamSemaphore = Semaphore(50);

  /// 直前に保存領域のキーへ使用したマイクロ秒。
  /// 同一マイクロ秒内での連番採番に使う。
  int _lastStorageKeyMicroseconds = -1;

  /// 同一マイクロ秒内で採番する連番。
  /// マイクロ秒が変わるたびに 0 へ戻す。
  int _storageKeySequence = 0;

  /// 現在バインドしているポート番号。
  /// サスペンドでソケットが無効化された後も参照できるよう、サーバとは別に保持する。
  int? _boundPort;

  /// 再バインドで再利用する shelf ハンドラ。
  shelf.Handler? _handler;

  /// 死活監視用タイマー（定期ヘルスチェックが有効な場合のみ動作する）。
  Timer? _healthCheckTimer;

  /// 進行中の復旧処理。多重実行を防ぐために保持する。
  Future<ProxyRecoveryResult>? _recoveryOperation;

  /// 再バインドを実行した回数。
  int _restartCount = 0;

  /// 再バインドを試行した時刻の履歴（1 分あたりの上限判定に使用）。
  final List<DateTime> _restartAttempts = [];

  /// 連続した復旧失敗回数（待機時間の算出に使用）。
  int _consecutiveRecoveryFailures = 0;

  /// 最終稼働確認の日時。
  DateTime? _lastProbeAt;

  /// 最終稼働確認の結果。
  bool? _lastProbeSucceeded;

  /// 最終復旧処理の判定種別。
  ProxyRecoveryCause? _lastRecoveryCause;

  /// 最終復旧処理が失敗した場合の内容。
  String? _lastRecoveryError;

  /// 直近の停止推定時間（ミリ秒）。
  int? _lastDowntimeMs;

  /// この proxy が使用したポートの集合。
  /// 旧ポート URL の読み替え対象を自インスタンスのポートに限定するために使う。
  final Set<int> _knownProxyPorts = <int>{};

  /// 停止処理と再バインドを排他にするためのロック。
  /// 停止後にソケットやバックグラウンドタイマーが残らないようにする。
  final Semaphore _lifecycleLock = Semaphore(1);

  /// 保存領域の初期化（段階 1 と段階 2）と復旧を直列化するためのロック。
  ///
  /// 鍵（secure storage 上の固定の名前）と Box（Hive への登録）は同じ isolate 内の
  /// インスタンスで共有されるため、インスタンスをまたいで直列化する。同時に
  /// 呼ばれても、鍵の生成と Box のオープンが重ならないようにする。static な
  /// フィールドと Hive への登録は isolate ごとのため、複数の isolate から同時に
  /// 使う場合は対象外。
  static final AsyncLock _storageInitializationLock = AsyncLock();

  /// 応答キャッシュを開く処理（移行を含む）の排他制御。
  ///
  /// 応答キャッシュの Box はインスタンスで共有されるため、インスタンスを
  /// またいで直列化する。移行は長くかかり得るため、Cookie API も使う
  /// [_storageInitializationLock] とは分ける。
  static final AsyncLock _cacheOpeningLock = AsyncLock();

  /// この isolate で稼働中または起動処理中の proxy。
  ///
  /// 復旧 API は Box を閉じて削除するため、どのインスタンスも保存領域を
  /// 使っていない場合に限って実行する。
  static final Set<OfflineWebProxy> _activeInstances = <OfflineWebProxy>{};

  /// この isolate の保存領域の世代。復旧 API が Box を削除・作り直すたびに進める。
  ///
  /// 復旧 API は呼び出したインスタンスの状態しか捨てられないため、別のインスタンスは
  /// 段階 1 を済ませたときの世代と比べ、違っていれば古い鍵を使わずに段階 1 から
  /// やり直す。
  static int _storageGeneration = 0;

  /// 実行中または完了済みの段階 1（鍵と Cookie Box）の結果。失敗した場合は捨てる。
  ///
  /// 別の error zone から待つ呼び出しにも失敗を伝えられるよう、Future 自体は
  /// 失敗させず、失敗も結果として持つ。
  Future<_StageOutcome<Box>>? _keyStageFuture;

  /// 段階 1 が完了しているかどうか。
  bool _keyStageCompleted = false;

  /// 実行中または完了済みの段階 2（キューなどの Box）の結果。失敗した場合は捨てる。
  Future<_StageOutcome<void>>? _dataStageFuture;

  /// 段階 2 が完了しているかどうか。
  bool _dataStageCompleted = false;

  /// Cookie と業務データの暗号化鍵の読み書きに使う窓口。
  final EncryptionKeyStorage _keyStorage;

  /// テストから差し替えた保存領域の処理と待ち時間。通常は `null`。
  final ProxyStorageTestHooks? _storageTestHooks;

  /// 段階 1 で確定した暗号化鍵。段階 2 で業務データの Box を開くために使う。
  Uint8List? _storageEncryptionKey;

  /// 段階 1 を済ませたときの保存領域の世代。済ませていない場合は `null`。
  int? _keyStageGeneration;

  /// このインスタンスで暗号化鍵を生成してからの経過時間の計測。生成していない
  /// 場合は `null`。生成した場合は、旧平文 Box の移行を待ち時間の後へ遅らせる。
  /// 端末の時計を戻しても遅れないよう、日時ではなく経過時間で判定する。
  Stopwatch? _encryptionKeyGeneratedStopwatch;

  /// 移行を待っている旧平文キューの Box。移行を待っていない場合は `null`。
  Box? _legacyQueueBox;

  /// 移行を待っている旧平文隔離の Box。移行を待っていない場合は `null`。
  Box? _legacyQuarantineBox;

  /// 移行を待っている旧平文ドロップ履歴の Box。移行を待っていない場合は `null`。
  Box? _legacyDroppedRequestBox;

  /// 移行を待っている旧平文 Box ごとのキーの一覧。
  ///
  /// 書き写したキーを暗号化 Box から消せなかった場合に備え、旧 Box が空になるまで
  /// 暗号化 Box にある同じキーを、再送・隔離の変更・履歴の削除・件数と一覧から外す。
  final Map<ProxyStorageBox, Set<String>> _pendingLegacyKeys = {};

  /// 遅らせた移行を始めるタイマー。
  Timer? _deferredMigrationTimer;

  /// 実行中の遅らせた移行。完了すると、移行した Box があったかどうかを返す。
  Future<bool>? _deferredMigrationFuture;

  /// 遅らせた移行が書き写しを始めているかどうか。
  bool _deferredMigrationCopying = false;

  /// 送信を終えたキューの 1 件の保存（隔離・履歴への記録とキューからの削除）。
  /// 保存中でない場合は `null`。stop() は Box を閉じる前にこれを待つ。
  Future<void>? _queuedItemSaving;

  /// stop() が Box を閉じ始めたかどうか。
  ///
  /// stop() が保存中の 1 件を待つと決めた後に始まった保存は待てないため、
  /// 送信を終えたキューの 1 件は、これが立っていれば保存を始めずにキューに残す
  /// （次の起動で再送する）。
  bool _isClosingStorage = false;

  /// 実行中の stop() の呼び出し数。同時に呼ばれた stop() がすべて終わるまで、
  /// 停止中フラグを下ろさない。
  int _pendingStopCount = 0;

  /// start() の処理中かどうか。`_isRunning` は起動の最後に立つため、
  /// 起動処理中の復旧 API を拒否するために別に持つ。
  bool _isStarting = false;

  /// stop() の処理中かどうか。キュー消化は次の 1 件へ進む前に、遅らせた移行は
  /// 書き写しを始める前に、これを見て抜ける。
  bool _isStopping = false;

  /// キュー消化と遅らせた移行を排他にするロック。
  ///
  /// 複数のロックを取る場合は、キュー消化 → 隔離 → ドロップ履歴の順に取る。
  final AsyncLock _queueDrainLock = AsyncLock();

  /// 隔離を変更する処理（追加・上限による削除・再送・破棄・全削除・移行）を
  /// 直列化するロック。
  final AsyncLock _quarantineLock = AsyncLock();

  /// ドロップ履歴を変更する処理（追加・確認済みへの変更・全削除・上限による削除・
  /// 移行）を直列化するロック。
  final AsyncLock _droppedRequestLock = AsyncLock();

  /// 段階 1 で特定した Hive の保存先ディレクトリ。
  String? _hiveDirectoryPath;

  /// このインスタンスが最後に Cookie の暗号化 Box を破棄した日時。
  DateTime? _lastCookieStorageDiscardedAt;

  /// このインスタンスが最後に Cookie の暗号化 Box を破棄した理由。
  StorageIntegrityFailure? _lastCookieStorageDiscardReason;

  /// プロキシサーバのインスタンスを生成します。
  OfflineWebProxy() : this._(null);

  /// 保存領域の処理を差し替えたインスタンスを生成します。
  ///
  /// テスト専用です。鍵の読み取りの失敗や、照合と移行の待ち時間を差し替えます。
  ///
  /// [hooks] 差し替える処理と待ち時間。
  @visibleForTesting
  OfflineWebProxy.withStorageTestHooks(ProxyStorageTestHooks hooks)
      : this._(hooks);

  /// インスタンスを生成します。
  ///
  /// [hooks] テストから差し替える保存領域の処理。通常は `null`。
  OfflineWebProxy._(ProxyStorageTestHooks? hooks)
      : _storageTestHooks = hooks,
        _keyStorage = hooks?.keyStorage ?? const SecureEncryptionKeyStorage();

  /// プロキシサーバを起動します。
  ///
  /// [config] 設定オブジェクト。省略時はデフォルト設定を使用します。
  ///
  /// Returns: 実際に使用されるポート番号。
  ///
  /// Throws:
  ///   * [ProxyStartException] サーバ起動に失敗した場合。既に稼働中、または
  ///     起動処理中の場合を含みます。
  ///   * [StorageIntegrityException] 暗号化した保存領域を使えない場合。
  ///     [ProxyStartException] のサブクラスで、包まずに送出します。何も
  ///     消していません。[StorageIntegrityException.failure] で理由を判別し、
  ///     必要なら利用者の確認を経て [recoverEncryptedStorage] を呼び出して
  ///     ください。
  ///   * [PortBindException] ポートバインドに失敗した場合。
  Future<int> start({ProxyConfig? config}) async {
    if (_isRunning) {
      throw ProxyStartException('Proxy server is already running', null);
    }
    if (_isStarting) {
      throw ProxyStartException('Proxy server is already starting', null);
    }

    _isStarting = true;
    _activeInstances.add(this);
    // 前回の stop() が残した停止中フラグを下ろし、キュー消化がすぐ抜け続けないようにする
    _isStopping = false;
    _isClosingStorage = false;
    try {
      if (_eventController.isClosed) {
        _eventController = StreamController<ProxyEvent>.broadcast();
      }

      // Hiveが初期化されていない場合は初期化
      if (!Hive.isAdapterRegistered(0)) {
        await Hive.initFlutter();
      }

      // 設定を読み込み
      _config = config ?? await _loadDefaultConfig();
      _validateHost();
      _validateHealthCheckPath();
      _validateStatusPath();
      _validateAutoReloadSettings();
      _validateRetentionSettings();
      _validateMirroredOrigins();
      _validateCorsSettings();
      _validateForwardWebViewCookieNames();
      _validateAuthRequiredStatusCodes();
      _validateQueueOwnerResolver();
      _compileConfiguredPatterns();
      _resetRecoveryState();
      _clearQueuePause();
      _queueHoldUntil = null;

      // ストレージを初期化
      await _initializeStorage();

      // 持ち主の記録が書き換えられた場合や消された場合は、誰の要求か
      // 分からないまま送らないよう一時停止する
      await _pauseQueueIfOwnerRecordUntrusted();

      // 隔離とドロップ履歴の保持上限を判定する（ロックを取れない場合は定期処理へ回す）
      await _enforceRetentionLimits();

      // 応答キャッシュは大きいほど開く時間と移行が長いため、起動を待たせずに裏で開く
      _cacheOpeningDone = false;
      _abortCacheOpening = false;
      _cacheOpening = _openCacheInBackground(++_cacheOpeningGeneration);

      // 旧ポート URL の読み替え対象として、直前のバインドポートを記録
      final persistedPort = await _loadPersistedPortForHost(_config!.host);
      if (persistedPort != null && persistedPort > 0) {
        _knownProxyPorts.add(persistedPort);
      }

      // 静的リソース一覧を初期化
      await _initializeStaticResourceIndex();

      // 上流到達性の判定状態を初期化する
      _resetUpstreamCircuit();

      // 接続状態の監視を開始し、起動時の実状態で初期値を確定する
      _startConnectivityMonitoring();
      await _initializeOnlineState();

      // 起動ごとの秘密値。再バインドでは作り直さない
      _accessToken = _generateAccessToken();

      // ルーターとミドルウェアを作成し、再バインドで再利用できるよう保持する
      final router = _createRouter();
      final handler = const shelf.Pipeline()
          .addMiddleware(_errorHandlingMiddleware)
          .addMiddleware(_leadingSlashNormalizationMiddleware)
          .addMiddleware(_requestLoggingMiddleware())
          .addMiddleware(_hostValidationMiddleware)
          // 秘密値を持たない要求は、パスを検査する前に 403 で断る。秘密値を
          // 持たない別アプリが、拒否のイベントを大量に出させられないようにする
          .addMiddleware(_accessTokenMiddleware)
          .addMiddleware(_requestPathValidationMiddleware)
          .addMiddleware(_corsMiddleware)
          .addMiddleware(_statisticsMiddleware)
          .addHandler(router.call);
      _handler = handler;

      // サーバを起動
      final server = await _bindServer(handler);
      _server = server;
      _boundPort = server.port;
      _knownProxyPorts.add(server.port);
      server.idleTimeout = _config!.serverIdleTimeout;

      _isRunning = true;
      _startedAt = DateTime.now();

      // サーバ起動イベントを発行
      _emitEvent(ProxyEventType.serverStarted, '', {
        'port': server.port,
        'host': _config!.host,
      });

      // バックグラウンドタスクを開始
      _startBackgroundTasks();

      return server.port;
    } on ProxyStartException {
      // 設定検証などで既に理由が確定している場合はそのまま伝播する
      rethrow;
    } catch (e) {
      throw ProxyStartException(
          'Failed to start proxy server: $e', e is Exception ? e : null);
    } finally {
      if (!_isRunning) {
        // 起動に失敗した場合は、開き始めた応答キャッシュの移行を打ち切って閉じる。
        // 待つ間に別の start() を受け付けないよう、起動処理中のまま待つ。
        // 別のインスタンスが開いていた Box は閉じない
        _abortCacheOpening = true;
        await _closeCacheAfterOpening(closeShared: false);
        _activeInstances.remove(this);
        _accessToken = null;
      }
      _isStarting = false;
    }
  }

  /// 応答キャッシュを開く処理です。`start()` の完了を待たずに裏で進めます。
  ///
  /// 開いた後に、古い形式や暗号化の設定を変える前の記録を移します
  /// （[ResponseCacheStore.open]）。停止を始めた場合と起動に失敗した場合は、
  /// 移行を打ち切ります。残りは次に開くときに移します。
  ///
  /// 開けなかった場合は応答キャッシュを使わずに動作を続け、
  /// [ProxyEventType.errorOccurred]（`phase: cacheOpen`）で知らせます。
  /// 例外は送出しません。
  ///
  /// [generation] この処理の世代（[_cacheOpeningGeneration]）。
  Future<void> _openCacheInBackground(int generation) async {
    final encryptionKey = _storageEncryptionKey;
    final directoryPath = _hiveDirectoryPath;
    final openedBoxes = <BoxBase>[];
    _cacheOpenedBoxes = openedBoxes;
    try {
      if (encryptionKey == null || directoryPath == null) {
        return;
      }
      await _storageTestHooks?.beforeCacheOpened?.call();
      await _cacheOpeningLock.synchronized(() async {
        // 起動の失敗や停止で、開く前に打ち切られた場合は開かない
        if (_shouldStopCacheOpening) {
          return;
        }
        _cacheStore = await _openCacheStore(
          directoryPath,
          encryptionKey,
          openedBoxes,
        );
        _cacheTotalBytes = null;
      });
    } catch (error) {
      await _closeBoxesQuietly(openedBoxes);
      _cacheStore = null;
      _cacheTotalBytes = null;
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'cacheOpen',
        'error': error.toString(),
      });
    } finally {
      if (generation == _cacheOpeningGeneration) {
        _cacheOpeningDone = true;
      }
    }
  }

  /// 応答キャッシュを開く処理を打ち切るべきかどうかです。
  ///
  /// 停止を始めた場合と、起動に失敗した場合に `true` です。
  bool get _shouldStopCacheOpening => _isStopping || _abortCacheOpening;

  /// 応答キャッシュを開く処理が終わるのを待ち、開いた応答キャッシュを
  /// 閉じます。
  ///
  /// 移行は [_shouldStopCacheOpening] を見て打ち切られるため、呼び出す前に
  /// 停止中か起動の失敗の状態にしておきます。例外は送出しません。
  ///
  /// [closeShared] 別のインスタンスと共有している Box も閉じる場合は `true`
  ///   （`stop()`）。`false` の場合は、開く処理が新たに開いた Box だけを
  ///   閉じます（起動の失敗）。
  Future<void> _closeCacheAfterOpening({required bool closeShared}) async {
    final opening = _cacheOpening;
    if (opening != null) {
      await opening;
    }
    // 開き終わってから保存を待つ応答を保存する処理は、停止中か起動の失敗の
    // ため書き込まずに終わる。書き込みの途中なら終わるのを待ってから閉じる
    final flush = _pendingCacheFlush;
    if (flush != null) {
      await flush;
    }
    _discardPendingCacheWrites();
    _pendingCacheFlush = null;
    try {
      if (closeShared) {
        await _cacheStore?.close();
      } else {
        await _closeBoxesQuietly(_cacheOpenedBoxes);
      }
    } catch (_) {
      // 閉じられなくても停止を続ける
    }
    _cacheStore = null;
    _cacheTotalBytes = null;
    _cacheOpening = null;
    _cacheOpenedBoxes = const [];
  }

  /// 応答キャッシュを開き終わるまで待ち、開いた応答キャッシュを返します。
  ///
  /// [timeout] 待つ時間の上限。省略した場合は開き終わるまで待ちます。
  ///
  /// Returns: 開いた応答キャッシュ。起動していない場合、開けなかった場合、
  ///   上限までに開き終わらなかった場合は `null`。
  Future<ResponseCacheStore?> _waitForCacheStore({Duration? timeout}) async {
    // 開き終わって預けた応答も無い通常時は、待つ処理を作らない
    if (_cacheOpening == null ||
        (_cacheOpeningDone && _pendingCacheFlush == null)) {
      final store = _cacheStore;
      return store != null && store.isOpen ? store : null;
    }
    final waiting = _waitForCacheOpeningAndPendingWrites();
    if (timeout == null) {
      await waiting;
    } else {
      await waiting.timeout(timeout, onTimeout: () {});
    }
    final store = _cacheStore;
    return store != null && store.isOpen ? store : null;
  }

  /// 応答キャッシュを開き終わり、開いている間に届いた応答を保存し終わるまで
  /// 待ちます（[_flushPendingCacheWrites]）。
  ///
  /// 開いていない場合や、開き終わって保存を待つ応答が無い場合は、待たずに
  /// 完了します。例外は送出しません。
  Future<void> _waitForCacheOpeningAndPendingWrites() async {
    final opening = _cacheOpening;
    if (opening != null && !_cacheOpeningDone) {
      await opening;
    }
    // 開いている間に預けた応答は、開き終わった時点で保存の処理に渡っている
    final flush = _pendingCacheFlush;
    if (flush != null) {
      await flush;
    }
  }

  /// 応答キャッシュを開き終わり、開いている間に届いた応答を保存し終わると
  /// 完了する `Future` です。
  ///
  /// `start()` は応答キャッシュを開き終わるのを待たずに返ります。開き終わる
  /// までは、オンラインの GET の応答をすぐに返し、保存は開き終わってから
  /// 裏で行います。キャッシュから返す要求は [ProxyConfig.requestTimeout] を
  /// 上限に開き終わるのを待ちます。
  /// 起動直後にオフラインで画面を表示する前に、待っておきたい場合に使います。
  ///
  /// 起動していない場合はすぐに完了します。`start()` の完了を待ってから
  /// 参照してください（完了前に参照すると、すぐに完了することがあります）。
  /// 開けなかった場合も、例外を送出せずに完了します
  /// （[ProxyEventType.errorOccurred]、`phase: cacheOpen` で知らせます）。
  Future<void> get cacheReady => _waitForCacheOpeningAndPendingWrites();

  /// プロキシサーバを停止します。
  ///
  /// Throws:
  ///   * [ProxyStopException] サーバ停止に失敗した場合。復旧処理との排他を
  ///     上限時間内に取得できなかった場合を含みます。
  Future<void> stop() async {
    if (!_isRunning) {
      return;
    }

    // キュー消化が次の 1 件へ進まず、遅らせた移行が書き写しを始めないよう、最初に立てる。
    // 同時に呼ばれた stop() がすべて終わるまで下ろさない
    _pendingStopCount++;
    _isStopping = true;
    _stopGeneration++;

    // 復旧処理と同時に実行されないよう排他制御する
    try {
      await _lifecycleLock.acquire();
    } catch (e) {
      // 取得できなかった場合は停止しないため、キュー消化と移行を止めたままにしない
      _finishStopCall();
      throw ProxyStopException(
        'Failed to stop proxy server: $e',
        e is Exception ? e : null,
      );
    }
    if (!_isRunning) {
      _finishStopCall();
      _lifecycleLock.release();
      return;
    }

    Object? failure;
    try {
      _queueDrainTimer?.cancel();
      _queueDrainTimer = null;
      _deferredMigrationTimer?.cancel();
      _deferredMigrationTimer = null;
      _cachePurgeTimer?.cancel();
      _cachePurgeTimer = null;
      _healthCheckTimer?.cancel();
      _healthCheckTimer = null;
      _upstreamProbeTimer?.cancel();
      _upstreamProbeTimer = null;

      await _server?.close();
      await _connectivitySubscription.cancel();

      // 書き写しを始めた遅らせた移行は、ネットワークを使わず短いため終わるのを待つ。
      // まだ始めていなければ、停止中フラグを見て取り消される。
      final deferredMigration = _deferredMigrationFuture;
      if (deferredMigration != null && _deferredMigrationCopying) {
        await deferredMigration;
      }

      // 送信を終えたキューの 1 件の保存も、ネットワークを使わず短いため終わるのを待つ。
      // 途中で Box を閉じると、隔離や履歴に記録したのにキューに残り、次の起動で二重になる。
      // この後に保存を始める 1 件は、閉じ始めたことを見てキューに残す
      _isClosingStorage = true;
      final queuedItemSaving = _queuedItemSaving;
      if (queuedItemSaving != null) {
        await queuedItemSaving;
      }

      // 応答キャッシュを開く処理（移行を含む）は、停止中のため打ち切られる。
      // 終わるのを待ってから閉じ、閉じた Box へ書き込まないようにする
      await _closeCacheAfterOpening(closeShared: true);

      // Hiveボックスを閉じる
      await _queueBox?.close();
      await _cookieBox?.close();
      await _portPreferenceBox?.close();
      await _webStorageBox?.close();
      await _idempotencyBox?.close();
      await _droppedRequestBox?.close();
      await _quarantinedRequestBox?.close();
      await _legacyQueueBox?.close();
      await _legacyQuarantineBox?.close();
      await _legacyDroppedRequestBox?.close();

      // HTTPクライアントを閉じる
      _httpClient?.close(force: true);
      _httpClient = null;
      _staticResourceAssetMap.clear();
      _staticResourceEntityTags.clear();
      _forceCachePatterns = const [];
      _authResumePatterns = const [];
      _queueExcludeRules = const [];
      _mirroredOrigins = const [];
      _corsAllowedOrigins = const {};
      _corsAllowsAnyOrigin = false;
    } catch (e) {
      failure = e;
    } finally {
      // 途中で失敗しても「稼働中だが実体なし」の状態を残さない
      _isRunning = false;
      _server = null;
      _boundPort = null;
      _handler = null;
      _accessToken = null;
      // 障害解析のため診断値は残し、実行制御状態のみ初期化する
      _resetRecoveryControlState();
      // 一時停止と送信の控えは永続化しないため、停止で解除する
      _clearQueuePause();
      _queueHoldUntil = null;
      // 閉じた Box を共有しないよう、次の起動や Cookie API で初期化し直す
      _keyStageFuture = null;
      _keyStageCompleted = false;
      _dataStageFuture = null;
      _dataStageCompleted = false;
      // 移行を待っている旧 Box は、次の起動の段階 2 で改めて開いて予約し直す
      _legacyQueueBox = null;
      _legacyQuarantineBox = null;
      _legacyDroppedRequestBox = null;
      _pendingLegacyKeys.clear();
      // キューの大きさの控えは、次の起動で開いた Box から数え直す
      _clearQueueEntryBytes();
      // 停止後の getStats() が前回の件数を返さないよう、未確認件数のキャッシュを捨てる
      _unacknowledgedDroppedCount = null;
      // 途中で失敗して閉じていない場合も、開く処理が終わってから復旧 API を
      // 受け付ける（稼働中のインスタンスから外す）
      if (_cacheOpening != null) {
        await _closeCacheAfterOpening(closeShared: true);
      }
      _activeInstances.remove(this);
      _isClosingStorage = false;
      _finishStopCall();
      _lifecycleLock.release();
    }

    if (failure != null) {
      throw ProxyStopException('Failed to stop proxy server: $failure',
          failure is Exception ? failure : null);
    }

    _emitEvent(ProxyEventType.serverStopped, '', {});
  }

  /// stop() の呼び出しを 1 つ終えます。
  ///
  /// 同時に呼ばれた stop() がすべて終わっていれば、停止中フラグを下ろします。
  void _finishStopCall() {
    _pendingStopCount--;
    if (_pendingStopCount <= 0) {
      _pendingStopCount = 0;
      _isStopping = false;
    }
  }

  /// プロキシサーバの動作状態を取得します。
  ///
  /// Returns: サーバが動作中の場合は `true`。
  bool get isRunning => _isRunning;

  /// proxy へ到達できる要求を WebView に限るための秘密値を取得します。
  ///
  /// [start] のたびに新しい値を生成し、自動復旧による再バインドでは
  /// 変えません。HTTP では返しません。[ProxyConfig.requireAccessToken] が
  /// 有効な場合（既定）は、WebView の読み込み前に [accessTokenCookieName] の
  /// Cookie として proxy の origin へ置いてください。置かないと、稼働確認を
  /// 除く全ての要求が `403` になります。
  ///
  /// Returns: 稼働中は秘密値（[start] がサーバを待ち受ける前から値が
  /// 入ります）。停止中と、起動に失敗した後は `null`。
  String? get accessToken => _accessToken;

  /// プロキシサーバのイベントストリームを取得します。
  ///
  /// リアルタイム監視やログ出力に使用できます。
  ///
  /// Returns: プロキシイベントのストリーム。
  Stream<ProxyEvent> get events => _eventController.stream;

  /// 現在バインドしているポート番号を取得します。
  ///
  /// Returns: 稼働中はポート番号。未起動時は `null`。
  int? get port => _boundPort;

  /// WebView から読み込む proxy のベース URI を取得します。
  ///
  /// Returns: `http://<host>:<port>` 形式の URI。未起動時は `null`。
  Uri? get baseUri {
    final boundPort = _boundPort;
    if (boundPort == null) {
      return null;
    }

    return Uri.parse('http://$_effectiveHost:$boundPort');
  }

  /// ヘルスチェックパスへ要求を送り、proxy が実際に応答するかを確認します。
  ///
  /// [timeout] は応答待ちの上限時間です。
  ///
  /// Returns: `204` を受け取った場合は `true`。接続失敗、タイムアウト、
  /// 想定外のステータスの場合は `false`。
  Future<bool> probe({Duration timeout = const Duration(seconds: 2)}) async {
    final boundPort = _boundPort;
    if (boundPort == null) {
      _recordProbeResult(false);
      return false;
    }

    // 死んだ keep-alive 接続を再利用しないよう、確認専用のクライアントを使う。
    // 本文は読み捨てるだけだが、自動解凍は共有クライアントと同じ扱いにそろえる。
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..autoUncompress = false;
    try {
      final uri =
          Uri.parse('http://$_effectiveHost:$boundPort$_healthCheckPath');
      final request = await client.getUrl(uri).timeout(timeout);
      final response = await request.close().timeout(timeout);
      await response.drain<void>();

      final succeeded = response.statusCode == HttpStatus.noContent;
      _recordProbeResult(succeeded);
      return succeeded;
    } catch (_) {
      _recordProbeResult(false);
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 稼働確認を行い、応答しない場合のみサーバを再バインドします。
  ///
  /// [probeTimeout] は稼働確認のタイムアウトです。
  /// [force] を `true` にすると稼働確認の結果にかかわらず再バインドします。
  /// [downtime] は停止推定時間です。イベントと診断情報へ記録します。
  ///
  /// Returns: 復旧結果。例外は送出せず、失敗内容は結果に含めます。
  Future<ProxyRecoveryResult> ensureRunning({
    Duration probeTimeout = const Duration(seconds: 2),
    bool force = false,
    Duration? downtime,
  }) {
    return _beginRecovery(
      probeTimeout: probeTimeout,
      force: force,
      downtime: downtime,
    );
  }

  /// WebView が報告したリソースエラーを起点に復旧を試みます。
  ///
  /// [errorCode] は WebView が報告したエラーコードです（診断情報として記録）。
  /// [failingUrl] は失敗した URL です。
  /// [isMainFrame] はメインフレームの失敗かどうかです（判定には使用しません）。
  ///
  /// Returns: 復旧結果。proxy と無関係な URL の場合は `unrelated` を返します。
  Future<ProxyRecoveryResult> recoverFromWebResourceError({
    int? errorCode,
    String? failingUrl,
    bool isMainFrame = true,
  }) async {
    final trimmedUrl = failingUrl?.trim();
    if (trimmedUrl == null || trimmedUrl.isEmpty) {
      return ProxyRecoveryResult(
        cause: ProxyRecoveryCause.unrelated,
        port: _boundPort,
      );
    }

    final targetUri = Uri.tryParse(trimmedUrl);
    if (targetUri == null || !_isRecoverableProxyUri(targetUri)) {
      return ProxyRecoveryResult(
        cause: ProxyRecoveryCause.unrelated,
        port: _boundPort,
      );
    }

    final previousPort = _boundPort;
    final result = await _beginRecovery(
      probeTimeout: const Duration(seconds: 2),
      force: false,
      webResourceErrorCode: errorCode,
      isMainFrame: isMainFrame,
    );

    if (result.cause == ProxyRecoveryCause.notStarted ||
        result.cause == ProxyRecoveryCause.recoveryFailed) {
      return result;
    }

    // ポートのみが異なる場合は再バインドせず URL の読み替えで復帰させる
    final hasStalePort =
        previousPort != null && _effectivePort(targetUri) != previousPort;
    final cause = result.restarted
        ? result.cause
        : (hasStalePort ? ProxyRecoveryCause.stalePort : result.cause);

    return ProxyRecoveryResult(
      cause: cause,
      restarted: result.restarted,
      port: result.port,
      portChanged: result.portChanged,
      reloadUri: resolveReloadUri(trimmedUrl),
      downtimeMs: result.downtimeMs,
      error: result.error,
    );
  }

  /// WebView が保持していた URL を、現行ポートで読み込める URL へ読み替えます。
  ///
  /// [lastUrl] は WebView が保持していた URL です。
  ///
  /// Returns: 読み替え後の URI。読み替え対象外の場合は `null`。
  Uri? resolveReloadUri(String lastUrl) {
    final boundPort = _boundPort;
    if (boundPort == null) {
      return null;
    }

    final targetUri = Uri.tryParse(lastUrl.trim());
    if (targetUri == null || !_isRecoverableProxyUri(targetUri)) {
      return null;
    }

    // 別ポートで動作する他のローカルサーバへの遷移を奪わないため、
    // この proxy が使用したポートに限って読み替える
    if (!_isKnownProxyPort(_effectivePort(targetUri))) {
      return null;
    }

    // ホスト表記は設定ホストへ揃え、パス以降はそのまま保持する
    return targetUri.replace(host: _effectiveHost, port: boundPort);
  }

  /// 死活監視と復旧に関する診断情報を取得します。
  ///
  /// Returns: 診断情報。
  Future<ProxyDiagnostics> getDiagnostics() async {
    final persistedPort = await _loadPersistedPortForHost(_effectiveHost);

    return ProxyDiagnostics(
      isRunning: _isRunning,
      port: _boundPort,
      preferredPort: _config?.preferredPort ?? 0,
      persistedPort: persistedPort,
      startedAt: _startedAt,
      lastProbeAt: _lastProbeAt,
      lastProbeSucceeded: _lastProbeSucceeded,
      restartCount: _restartCount,
      lastRecoveryCause: _lastRecoveryCause,
      lastRecoveryError: _lastRecoveryError,
      lastDowntimeMs: _lastDowntimeMs,
      isOnline: _isOnline,
      onlineDecisionSource: _onlineDecisionSource,
      isUpstreamReachable: _isUpstreamReachable,
      upstreamCircuitState: _upstreamCircuitState,
      consecutiveUpstreamFailures: _consecutiveUpstreamFailures,
      lastUpstreamSuccessAt: _lastUpstreamSuccessAt,
      lastCookieStorageDiscardedAt: _lastCookieStorageDiscardedAt,
      lastCookieStorageDiscardReason: _lastCookieStorageDiscardReason,
    );
  }

  /// 内部状態を変更せずサーバのソケットのみを閉じます。
  ///
  /// 端末のサスペンドでソケットが無効化された「ソケット死亡」状態を
  /// テストで再現するための入口です。テスト以外では使用しません。
  ///
  /// Returns: 処理完了を表す Future。
  @visibleForTesting
  Future<void> closeServerSocketForTesting() async {
    final server = _server;
    if (server == null) {
      return;
    }

    try {
      await server.close(force: true);
    } catch (_) {
      // 既に閉じられている場合は無視する
    }
  }

  /// 要求ログを出力するミドルウェアを返します。
  ///
  /// 処理中に例外が起きた要求のログの形式を、テストで確かめるための入口
  /// です。テスト以外では使用しません。
  ///
  /// Returns: proxy が使うのと同じ要求ログのミドルウェア。
  @visibleForTesting
  shelf.Middleware requestLoggingMiddlewareForTesting() =>
      _requestLoggingMiddleware();

  /// 稼働確認に使用するパスを返します。
  String get _healthCheckPath {
    final configuredPath = _config?.healthCheckPath.trim() ?? '';
    if (configuredPath.isEmpty) {
      return _defaultHealthCheckPath;
    }

    return configuredPath.startsWith('/') ? configuredPath : '/$configuredPath';
  }

  /// バインド対象のホスト名を返します。
  String get _effectiveHost {
    final configuredHost = _config?.host ?? '';
    return configuredHost.isNotEmpty ? configuredHost : _defaultLoopbackHost;
  }

  /// 状態通知に使用するパスを返します。
  ///
  /// Returns: 設定値。空の場合は空文字列（無効）。
  String get _statusPath {
    final configuredPath = _config?.statusPath.trim() ?? _defaultStatusPath;
    return configuredPath;
  }

  /// 統計やイベントの対象外とする proxy 内部のエンドポイントかを返します。
  ///
  /// ルーター（[_createRouter]）が内部エンドポイントのハンドラへ渡す要求
  /// だけを対象とし、メソッドとパスの両方をルーターの登録と一致させます。
  /// 一致しない要求はルーターが転送経路で扱うため、統計・CORS・要求ログの
  /// 対象に残します。ただし WebStorage の受け渡し（[_isWebStorageBridgePath]）
  /// は、設定とメソッドによらず上流へ転送しないため、常に内部扱いにします。
  ///
  /// [request] 判定する要求。
  ///
  /// Returns: 内部エンドポイント宛ての場合は `true`。
  bool _isInternalEndpointRequest(shelf.Request request) {
    // 稼働確認は GET / HEAD だけを内部扱いとし、他のメソッドは従来どおり
    // 通常の転送経路として統計へ計上する
    if (_isHealthCheckRequest(request)) {
      return true;
    }

    final method = request.method.toUpperCase();
    final normalizedPath = _normalizedRequestPath(request);

    // 状態通知は GET だけを登録しており、shelf_router は GET に HEAD を加える
    final statusPath = _statusPath;
    if (statusPath.isNotEmpty &&
        normalizedPath == statusPath &&
        (method == 'GET' || method == 'HEAD')) {
      return true;
    }

    // WebStorage の受け渡しは、無効な間やメソッドが違う場合も上流へ転送せず
    // proxy が応答するため、メソッドと設定によらず内部扱いにする
    if (_isWebStorageBridgePath(normalizedPath)) {
      return true;
    }

    // 無効な間は通常の転送経路のため、統計からも外さない
    if (!(_config?.enableAdminApi ?? false)) {
      return false;
    }

    if (normalizedPath == '$_adminPathPrefix/quarantine') {
      return method == 'GET' || method == 'HEAD';
    }
    if (_adminQuarantineRetryPathPattern.hasMatch(normalizedPath)) {
      return method == 'POST';
    }
    if (_adminQuarantineItemPathPattern.hasMatch(normalizedPath)) {
      return method == 'DELETE';
    }
    return false;
  }

  /// proxy 自身の origin からの要求かどうかを返します。
  ///
  /// 同一 origin の `fetch` は `Origin` を送らないことがあるため、ヘッダが
  /// 無い場合は許可します。別 origin のページから内部エンドポイントを
  /// 操作されないよう、値がある場合は proxy 自身の origin とだけ一致させます。
  ///
  /// [request] 判定する要求。
  ///
  /// Returns: 許可する場合は `true`。
  bool _isSameOriginInternalRequest(shelf.Request request) {
    final origin = request.headers['origin'];
    if (origin == null || origin.trim().isEmpty) {
      return true;
    }

    final proxyBaseUri = baseUri;
    if (proxyBaseUri == null) {
      return false;
    }

    final requestOrigin = Uri.tryParse(origin.trim());
    if (requestOrigin == null) {
      return false;
    }

    if (requestOrigin.scheme != proxyBaseUri.scheme ||
        requestOrigin.port != proxyBaseUri.port) {
      return false;
    }

    if (requestOrigin.host == proxyBaseUri.host) {
      return true;
    }

    // 127.0.0.1 と localhost は同じ proxy を指すため、どちらでも許可する
    return _isLoopbackHost(requestOrigin.host) &&
        _isLoopbackHost(proxyBaseUri.host);
  }

  /// 内部エンドポイントの JSON 応答を組み立てます。
  ///
  /// [statusCode] 応答のステータスコード。
  /// [body] JSON へ変換する内容。
  ///
  /// Returns: JSON 応答。
  shelf.Response _buildInternalJsonResponse(
    int statusCode,
    Map<String, dynamic> body,
  ) {
    return shelf.Response(
      statusCode,
      body: jsonEncode(body),
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        // 状態は都度変わるため、WebView 側にも保存させない
        'Cache-Control': 'no-store',
      },
    );
  }

  /// 状態通知エンドポイントの要求を処理します。
  ///
  /// クエリに `idempotencyKey` を指定した場合は、そのキーの要求の状態
  /// （[getRequestStatuses]）を `requests` として加えます。指定しない場合は
  /// 従来と同じ内容を返します。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 現在の状態を表す JSON 応答。キーが多すぎる・長すぎる場合は
  ///   `400`、保存領域を読めない場合は `503`。
  Future<shelf.Response> _handleStatusRequest(shelf.Request request) async {
    if (!_isSameOriginInternalRequest(request)) {
      return _buildInternalJsonResponse(
        HttpStatus.forbidden,
        {'error': 'origin is not allowed'},
      );
    }

    // 復号できないクエリは、shelf がハンドラへ渡す前に 400 で拒否する
    final requestedKeys =
        request.url.queryParametersAll[_statusIdempotencyKeyParameter];
    List<RequestStatus>? requestStatuses;
    if (requestedKeys != null) {
      final keys = [
        for (final key in requestedKeys)
          if (key.trim().isNotEmpty) key.trim(),
      ];
      if (keys.length > _maxStatusIdempotencyKeys) {
        return _buildInternalJsonResponse(HttpStatus.badRequest, {
          'error': 'too many idempotencyKey values '
              '(max $_maxStatusIdempotencyKeys)',
        });
      }
      if (keys.any((key) => key.length > _maxStatusIdempotencyKeyLength)) {
        return _buildInternalJsonResponse(HttpStatus.badRequest, {
          'error': 'idempotencyKey is too long '
              '(max $_maxStatusIdempotencyKeyLength characters)',
        });
      }

      try {
        requestStatuses = await getRequestStatuses(keys);
      } on QueueOperationException {
        // unknown と答えると、画面は送信待ちの記録を消してしまうため区別する
        return _buildInternalJsonResponse(
          HttpStatus.serviceUnavailable,
          {'error': 'request states are not available'},
        );
      }
    }

    final stats = await getStats();

    return _buildInternalJsonResponse(HttpStatus.ok, {
      if (requestStatuses != null)
        'requests': requestStatuses
            .map((status) => status.toMap())
            .toList(growable: false),
      'isOnline': _isOnline,
      'onlineDecisionSource': _onlineDecisionSource.name,
      'isUpstreamReachable': _isUpstreamReachable,
      'upstreamCircuitState': _upstreamCircuitState.name,
      'queueLength': stats.queueLength,
      'quarantinedCount': stats.quarantinedCount,
      'unacknowledgedDroppedCount': stats.unacknowledgedDroppedCount,
      'queuePausedReason': stats.queuePausedReason?.name,
      'queuePausedUntil': stats.queuePausedUntil?.toIso8601String(),
      // 状態通知は画面から誰でも読めるため、設定によらずクエリを載せない。
      // Dart API の recentResendResults は完全な URL のまま
      'recentResendResults': _recentResendResults
          .map((result) => result.toMap(includeQuery: false))
          .toList(growable: false),
    });
  }

  /// 隔離キューの一覧を返します。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 隔離されたリクエストの一覧を表す JSON 応答。
  Future<shelf.Response> _handleAdminQuarantineList(
    shelf.Request request,
  ) async {
    if (!_isSameOriginInternalRequest(request)) {
      return _buildInternalJsonResponse(
        HttpStatus.forbidden,
        {'error': 'origin is not allowed'},
      );
    }

    final requests = await getQuarantinedRequests();
    return _buildInternalJsonResponse(HttpStatus.ok, {
      'requests': requests
          .map((request) => {
                'id': request.id,
                'url': request.url,
                'method': request.method,
                'quarantinedAt':
                    request.quarantinedAt.toUtc().toIso8601String(),
                'queuedAt': request.queuedAt.toUtc().toIso8601String(),
                'acceptedAt': request.acceptedAt.toUtc().toIso8601String(),
                'reason': request.reason,
                'statusCode': request.statusCode,
                'errorMessage': request.errorMessage,
                'pendingMigration': request.pendingMigration,
                'idempotencyKey': request.idempotencyKey,
                // 応答本文の先頭は個人情報を含み得るため、WebView へ返さない
              })
          .toList(growable: false),
    });
  }

  /// 隔離されたリクエストをキューへ戻します。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 再送を受け付けたかどうかを表す JSON 応答。
  Future<shelf.Response> _handleAdminQuarantineRetry(
    shelf.Request request,
    String id,
  ) async {
    if (!_isSameOriginInternalRequest(request)) {
      return _buildInternalJsonResponse(
        HttpStatus.forbidden,
        {'error': 'origin is not allowed'},
      );
    }

    final result = await _retryQuarantinedRequestInternal(id);
    return switch (result) {
      _QuarantineOperationResult.done =>
        _buildInternalJsonResponse(HttpStatus.ok, {'retried': true}),
      // 移行を待っている記録は、見つからない（404）ではなく操作できない状態として返す
      _QuarantineOperationResult.pendingMigration => _buildInternalJsonResponse(
          HttpStatus.conflict,
          {
            'retried': false,
            'error': 'quarantined request is waiting for storage migration',
          },
        ),
      _QuarantineOperationResult.notFound => _buildInternalJsonResponse(
          HttpStatus.notFound,
          {'retried': false, 'error': 'quarantined request was not found'},
        ),
    };
  }

  /// 隔離されたリクエストを破棄します。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 破棄したかどうかを表す JSON 応答。
  Future<shelf.Response> _handleAdminQuarantineDiscard(
    shelf.Request request,
    String id,
  ) async {
    if (!_isSameOriginInternalRequest(request)) {
      return _buildInternalJsonResponse(
        HttpStatus.forbidden,
        {'error': 'origin is not allowed'},
      );
    }

    final result = await _discardQuarantinedRequestInternal(id);
    return switch (result) {
      _QuarantineOperationResult.done =>
        _buildInternalJsonResponse(HttpStatus.ok, {'discarded': true}),
      // 移行を待っている記録は、見つからない（404）ではなく操作できない状態として返す
      _QuarantineOperationResult.pendingMigration => _buildInternalJsonResponse(
          HttpStatus.conflict,
          {
            'discarded': false,
            'error': 'quarantined request is waiting for storage migration',
          },
        ),
      _QuarantineOperationResult.notFound => _buildInternalJsonResponse(
          HttpStatus.notFound,
          {'discarded': false, 'error': 'quarantined request was not found'},
        ),
    };
  }

  /// 稼働確認要求かどうかを返します。
  ///
  /// 稼働確認として扱うのは `GET` と `HEAD` のみです。
  bool _isHealthCheckRequest(shelf.Request request) {
    final method = request.method.toUpperCase();
    if (method != 'GET' && method != 'HEAD') {
      return false;
    }

    return _normalizedRequestPath(request) == _healthCheckPath;
  }

  /// ルーターが照合するのと同じ形の要求のパスを返します。
  ///
  /// [request] 対象の要求。
  ///
  /// Returns: 先頭に `/` を付けた要求のパス。
  String _normalizedRequestPath(shelf.Request request) {
    // shelf_router と同じく `'/${request.url.path}'` で組み立てる。先頭の
    // `/` の重複は _leadingSlashNormalizationMiddleware がまとめてある
    return '/${request.url.path}';
  }

  /// 要求ログを出力するミドルウェアを返します。
  ///
  /// 表示中の代替ページは状態通知を一定間隔で読むため、そのまま記録すると
  /// ログが埋まります。GET / HEAD の稼働確認と GET の状態通知だけを出力から
  /// 外し、管理 API や同じパスへの他メソッドの要求は従来どおり記録します。
  ///
  /// クエリには検索語や一度きりの符号、セッション識別子が入ることが多く、
  /// 端末のログは他のアプリや収集基盤から読まれ得るため、`shelf.logRequests`
  /// は使わず、時刻、経過時間、メソッド、ステータス、パスの 1 行を
  /// [debugPrint] で出力します。クエリがある場合はパスの後ろに `?…` とだけ
  /// 出し、値は出しません。処理中に例外が起きた場合は、例外の型だけを出力して
  /// そのまま送出します（本文やメッセージに URL や値が含まれ得るため）。
  ///
  /// Returns: 要求ログを出力するミドルウェア。
  shelf.Middleware _requestLoggingMiddleware() {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) {
        if (_isUnloggedInternalRequest(request)) {
          return innerHandler(request);
        }

        final startTime = DateTime.now();
        final watch = Stopwatch()..start();
        return Future.sync(() => innerHandler(request)).then(
          (response) {
            debugPrint(_formatRequestLogLine(
              startTime: startTime,
              elapsed: watch.elapsed,
              request: request,
              outcome: '[${response.statusCode}]',
            ));
            return response;
          },
          onError: (Object error, StackTrace stackTrace) {
            if (error is shelf.HijackException) {
              throw error;
            }
            debugPrint(_formatRequestLogLine(
              startTime: startTime,
              elapsed: watch.elapsed,
              request: request,
              outcome: '[ERROR ${error.runtimeType}]',
            ));
            Error.throwWithStackTrace(error, stackTrace);
          },
        );
      };
    };
  }

  /// 要求ログの 1 行を組み立てます。
  ///
  /// [startTime] 要求を受けた時刻。
  /// [elapsed] 応答までの経過時間。
  /// [request] 対象の要求。
  /// [outcome] ステータス（`[200]` など）または失敗の区分。
  ///
  /// Returns: 時刻、経過時間、メソッド、結果、パスを並べた 1 行。クエリが
  ///   ある場合はパスの後ろに `?…` を付け、クエリの値は含めません。
  static String _formatRequestLogLine({
    required DateTime startTime,
    required Duration elapsed,
    required shelf.Request request,
    required String outcome,
  }) {
    final requestedUri = request.requestedUri;
    final querySuffix = requestedUri.hasQuery ? '?…' : '';
    return '${startTime.toIso8601String()} '
        '${elapsed.toString().padLeft(15)} '
        '${request.method.padRight(7)} $outcome '
        '${requestedUri.path}$querySuffix';
  }

  /// 要求ログへ出力しない内部要求かどうかを返します。
  ///
  /// [request] 判定する要求。
  ///
  /// Returns: GET / HEAD の稼働確認、または GET の状態通知の場合は `true`。
  bool _isUnloggedInternalRequest(shelf.Request request) {
    if (_isHealthCheckRequest(request)) {
      return true;
    }

    final statusPath = _statusPath;
    if (statusPath.isEmpty || request.method.toUpperCase() != 'GET') {
      return false;
    }

    return _normalizedRequestPath(request) == statusPath;
  }

  /// 稼働確認要求に応答します。
  ///
  /// [request] は受信した稼働確認要求です。
  ///
  /// Returns: 本文を持たない 204 応答。
  shelf.Response _handleHealthCheck(shelf.Request request) {
    return shelf.Response(
      HttpStatus.noContent,
      headers: {'Cache-Control': 'no-store'},
    );
  }

  /// この proxy が使用した可能性のあるポートかどうかを返します。
  ///
  /// 起動後にバインドしたポート、永続化された直前のバインドポート、
  /// および `preferredPort` を対象とします。
  bool _isKnownProxyPort(int port) {
    if (port <= 0) {
      return false;
    }

    if (port == _boundPort || _knownProxyPorts.contains(port)) {
      return true;
    }

    final preferredPort = _config?.preferredPort ?? 0;
    return preferredPort > 0 && port == preferredPort;
  }

  /// 待ち受けるホストの設定値を検証し、`Host` ヘッダとして受け付ける
  /// ホスト名の一覧を組み立てます。
  ///
  /// proxy は秘密値の Cookie や保存した資格情報を使って上流へ要求するため、
  /// 端末の外から届く要求を受け付けません。loopback 以外の値を許す設定は
  /// 設けていません。
  ///
  /// Throws:
  ///   * [ProxyStartException] [ProxyConfig.host] が `localhost`、
  ///     `127.0.0.0/8` の IPv4 アドレス、`::1` のいずれでもない場合。
  void _validateHost() {
    final configuredHost = (_config?.host ?? '127.0.0.1').trim();
    final lowerHost = configuredHost.toLowerCase();
    final String allowedName;
    if (lowerHost == 'localhost') {
      allowedName = lowerHost;
    } else {
      final address = InternetAddress.tryParse(configuredHost);
      if (address == null || !address.isLoopback) {
        throw ProxyStartException(
          'host must be a loopback address (127.0.0.0/8, ::1 or localhost): '
          '$configuredHost',
          null,
        );
      }
      allowedName =
          address.type == InternetAddressType.IPv6 ? '[$lowerHost]' : lowerHost;
    }

    _allowedHostNames = {allowedName, '127.0.0.1', 'localhost', '[::1]'};
  }

  /// ヘルスチェックパスの設定値を検証します。
  ///
  /// Throws:
  ///   * [ProxyStartException] パスとして使用できない値が指定された場合。
  void _validateHealthCheckPath() {
    final configuredPath = _config?.healthCheckPath.trim() ?? '';
    if (configuredPath.isEmpty) {
      return;
    }

    if (!configuredPath.startsWith('/')) {
      throw ProxyStartException(
        'healthCheckPath must start with "/": $configuredPath',
        null,
      );
    }

    // shelf_router のパスパラメータ記法を含むと業務ルートを広く奪うため拒否する
    if (RegExp(r'[<>?#\s]').hasMatch(configuredPath)) {
      throw ProxyStartException(
        'healthCheckPath must not contain "<", ">", "?", "#" or whitespace: '
        '$configuredPath',
        null,
      );
    }
  }

  /// ミラー対象 origin の設定値を検証します。
  ///
  /// 誤った値のままでも書き換えと中継が静かに行われないだけで動作は続くため、
  /// 設定の誤りに気付けるよう起動時に弾きます。
  ///
  /// Throws:
  ///   * [ProxyStartException] origin として解釈できない値がある場合。
  void _validateMirroredOrigins() {
    for (final origin in _config?.mirroredOrigins ?? const <String>[]) {
      if (_tryNormalizeMirroredOrigin(origin) == null) {
        throw ProxyStartException(
          'mirroredOrigins must be an http(s) origin without a path, '
          'such as "https://cdn.example.com": $origin',
          null,
        );
      }
    }
  }

  /// CORS の設定値を検証します。
  ///
  /// [ProxyConfig.addCorsHeaders] を有効にしたのに許可する origin が無いと、
  /// どの要求にも CORS ヘッダが付かず、設定の誤りに気付けないため弾きます。
  /// [ProxyConfig.corsAllowedOrigins] の形式は、無効な間も検証します。
  ///
  /// Throws:
  ///   * [ProxyStartException] origin として解釈できない値、`'*'` と他の値の
  ///     混在がある場合、または [ProxyConfig.addCorsHeaders] が `true` で
  ///     [ProxyConfig.corsAllowedOrigins] が空の場合。
  void _validateCorsSettings() {
    final config = _config;
    if (config == null) {
      return;
    }

    final origins = config.corsAllowedOrigins;
    final hasWildcard = origins.any((origin) => origin.trim() == '*');
    if (hasWildcard && origins.length > 1) {
      throw ProxyStartException(
        'corsAllowedOrigins must not combine "*" with other origins',
        null,
      );
    }

    if (!hasWildcard) {
      for (final origin in origins) {
        if (_tryNormalizeMirroredOrigin(origin) == null) {
          throw ProxyStartException(
            'corsAllowedOrigins must be "*" or an http(s) origin without a '
            'path, such as "https://app.example.com": $origin',
            null,
          );
        }
      }
    }

    if (config.addCorsHeaders && origins.isEmpty) {
      throw ProxyStartException(
        'addCorsHeaders requires at least one entry in corsAllowedOrigins',
        null,
      );
    }
  }

  /// 上流へ渡す WebView の Cookie 名の設定値を検証します。
  ///
  /// Cookie ヘッダに書けない名前は一致し得ず、設定の誤りに気付けないため
  /// 弾きます。秘密値の Cookie は上流へ渡さないため指定できません。
  ///
  /// Throws:
  ///   * [ProxyStartException] RFC 6265 の token でない名前、
  ///     [accessTokenCookieName]、または `'*'` と他の名前の混在がある場合。
  void _validateForwardWebViewCookieNames() {
    final names = _config?.forwardWebViewCookieNames ?? const <String>{};
    if (names.contains('*') && names.length > 1) {
      throw ProxyStartException(
        'forwardWebViewCookieNames must not combine "*" with other names',
        null,
      );
    }

    for (final name in names) {
      if (name == '*') {
        continue;
      }
      if (name == accessTokenCookieName) {
        throw ProxyStartException(
          'forwardWebViewCookieNames must not contain '
          '$accessTokenCookieName',
          null,
        );
      }
      if (!_cookieNameTokenPattern.hasMatch(name)) {
        // 名前は秘密値ではないが、制御文字を含み得るためそのまま載せない
        throw ProxyStartException(
          'forwardWebViewCookieNames must contain only RFC 6265 cookie '
          'names (token characters)',
          null,
        );
      }
    }
  }

  /// RFC 6265 の cookie-name（RFC 2616 の token）に一致する正規表現。
  static final RegExp _cookieNameTokenPattern =
      RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

  /// 認証が必要を示すステータスコードの設定値を検証します。
  ///
  /// 2xx は成功、5xx は再試行として扱いが決まっているため、3xx と 4xx だけを
  /// 受け付けます。
  ///
  /// Throws:
  ///   * [ProxyStartException] 300 から 499 の範囲外の値がある場合。
  void _validateAuthRequiredStatusCodes() {
    for (final statusCode
        in _config?.authRequiredStatusCodes ?? const <int>{}) {
      if (statusCode < 300 || statusCode > 499) {
        throw ProxyStartException(
          'authRequiredStatusCodes must be between 300 and 499: $statusCode',
          null,
        );
      }
    }
  }

  /// 持ち主の判定関数の設定を検証します。
  ///
  /// 判定関数はログインの成功で呼ばれるため、ログインのパスが無いと
  /// 持ち主が決まらず、保護が効かないまま気付けません。
  ///
  /// Throws:
  ///   * [ProxyStartException] 判定関数があるのに
  ///     [ProxyConfig.authResumePaths] が空の場合。
  void _validateQueueOwnerResolver() {
    final config = _config;
    if (config != null &&
        config.queueOwnerResolver != null &&
        config.authResumePaths.isEmpty) {
      throw ProxyStartException(
        'queueOwnerResolver requires authResumePaths',
        null,
      );
    }
  }

  /// 設定に含まれるパスパターンを起動時に組み立てます。
  ///
  /// リクエストのたびに正規表現を生成しないよう、`start()` で一度だけ
  /// 変換して保持します。
  void _compileConfiguredPatterns() {
    _forceCachePatterns =
        PathPattern.compileAll(_config?.forceCachePaths ?? const []);
    _authResumePatterns =
        PathPattern.compileAll(_config?.authResumePaths ?? const []);
    _queueExcludeRules = (_config?.queueExcludePaths ?? const [])
        .map((rule) => (pattern: PathPattern(rule.path), rule: rule))
        .toList(growable: false);
    _mirroredOrigins = (_config?.mirroredOrigins ?? const <String>[])
        .map(_tryNormalizeMirroredOrigin)
        .whereType<Uri>()
        .toList(growable: false);

    final corsOrigins = _config?.corsAllowedOrigins ?? const <String>[];
    _corsAllowsAnyOrigin = corsOrigins.any((origin) => origin.trim() == '*');
    _corsAllowedOrigins = _corsAllowsAnyOrigin
        ? const {}
        : corsOrigins.map(_tryNormalizeMirroredOrigin).whereType<Uri>().toSet();
  }

  /// 直近のキュー再送結果を取得します。
  ///
  /// 再送は画面の裏側で行われるため、結果が要求元へ返りません。上流が実際に
  /// 記録した内容と突き合わせたい場合に参照してください。本文は含みません。
  ///
  /// 監視用にメモリ上へ保持するだけで、永続化しません。件数は最大 20 件で、
  /// アプリのプロセスが終了すると失われます。
  ///
  /// Returns: 新しいものが末尾になる再送結果の一覧。
  List<QueueResendResult> get recentResendResults =>
      List.unmodifiable(_recentResendResults);

  /// 更新系リクエストをキューへ入れない規則を探します。
  ///
  /// [method] リクエストのHTTPメソッド。
  /// [path] リクエストのパス。
  ///
  /// Returns: 一致した規則。該当が無い場合は `null`。
  QueueExcludeRule? _findQueueExcludeRule(String method, String path) {
    if (_queueExcludeRules.isEmpty) {
      return null;
    }

    // 照合対象はパスのみのため、クエリとフラグメントを落とす
    final pathOnly = path.split('?').first.split('#').first;
    final normalizedMethod = method.toUpperCase();

    for (final entry in _queueExcludeRules) {
      final methods = entry.rule.methods;
      // 空指定は「キュー対象の更新系すべて」を意味する
      if (methods.isNotEmpty &&
          !methods.any((value) => value.toUpperCase() == normalizedMethod)) {
        continue;
      }
      if (entry.pattern.matches(pathOnly)) {
        return entry.rule;
      }
    }

    return null;
  }

  /// キューへ入れずに返す応答を組み立てます。
  ///
  /// 成功と誤認されないよう、キュー投入と区別できるヘッダを付けます。
  ///
  /// [rule] 一致した規則。
  ///
  /// Returns: 規則に従った応答。
  shelf.Response _buildQueueExcludedResponse(QueueExcludeRule rule) {
    return _buildConfiguredResponse(
      rule.response,
      extraHeaders: {
        'X-Offline-Queued': '0',
        'X-Offline-Excluded': '1',
        'Connection': 'close',
      },
    );
  }

  /// 受付時刻ヘッダへ載せる値を決めます。
  ///
  /// オフラインで行った操作の発生時刻を上流へ伝えるため、最初の転送と
  /// 以降の再送で同じ値を送ります。タイムゾーンの解釈が割れないよう UTC で
  /// 表現します。
  ///
  /// キューへも保存するため、ヘッダ付与が無効でも値自体は決めます。
  ///
  /// Returns: UTC の ISO 8601 文字列。
  String _resolveAcceptedAt() {
    return DateTime.now().toUtc().toIso8601String();
  }

  /// キューデータから受付時刻を取り出します。
  ///
  /// 受付時刻を持たない旧バージョンのデータは、キューへ保存した時刻で補います。
  ///
  /// [data] キューデータ。
  ///
  /// Returns: UTC の ISO 8601 文字列。決められない場合は `null`。
  String? _resolveQueuedAcceptedAt(Map data) {
    final acceptedAt = data['acceptedAt'] as String?;
    if (acceptedAt != null && acceptedAt.isNotEmpty) {
      return acceptedAt;
    }

    final queuedAt = DateTime.tryParse(data['queuedAt'] as String? ?? '');
    return queuedAt?.toUtc().toIso8601String();
  }

  /// 受付時刻ヘッダを上流リクエストへ付与します。
  ///
  /// 値は proxy 自身の観測結果のため、クライアントが同名のヘッダを送っていた
  /// 場合も proxy の値で上書きします。
  ///
  /// [ioRequest] 送信する上流リクエスト。
  /// [acceptedAt] 受付時刻。`null` の場合は付与しません。
  void _applyAcceptedAtHeader(HttpClientRequest ioRequest, String? acceptedAt) {
    if (acceptedAt == null || !(_config?.enableAcceptedAtHeader ?? true)) {
      return;
    }

    ioRequest.headers.set(
      _config?.acceptedAtHeaderName ?? _defaultAcceptedAtHeaderName,
      acceptedAt,
    );
  }

  /// 再送ヘッダを付与するかどうかを返します。
  ///
  /// Returns: 付与する場合は `true`。
  bool get _isReplayHeaderEnabled => _config?.enableReplayHeader ?? true;

  /// 再送ヘッダの名前を返します。
  ///
  /// Returns: 設定済みのヘッダ名。
  String get _replayHeaderName =>
      _config?.replayHeaderName ?? _defaultReplayHeaderName;

  /// 再送ヘッダを上流リクエストへ付与します。
  ///
  /// キューから送る更新系であることを上流へ伝えます。クライアントが同名の
  /// ヘッダを送っていた場合も proxy の値で上書きし、画面のスクリプトから
  /// キューからの送信を装えないようにします。
  ///
  /// [ioRequest] 送信する上流リクエスト。
  void _applyReplayHeader(HttpClientRequest ioRequest) {
    if (!_isReplayHeaderEnabled) {
      return;
    }

    ioRequest.headers.set(_replayHeaderName, '1');
  }

  /// キュー再送の結果を記録し、イベントとして通知します。
  ///
  /// [data] 再送したキューデータ。
  /// [statusCode] 上流から返されたステータスコード。到達できない場合は `0`。
  /// [success] 上流が受け付けたかどうか。
  /// [dropReason] キューから取り除いた理由。
  /// [willRetry] キューへ残して再試行するかどうか。
  void _recordResendResult(
    Map data, {
    required int statusCode,
    required bool success,
    String? dropReason,
    required bool willRetry,
  }) {
    final result = QueueResendResult(
      url: data['url'] as String? ?? '',
      method: data['method'] as String? ?? '',
      statusCode: statusCode,
      success: success,
      idempotencyKey: data['idempotencyKey'] as String?,
      dropReason: dropReason,
      willRetry: willRetry,
      // JSON へ出したときにタイムゾーンの解釈が割れないよう UTC で表す
      attemptedAt: DateTime.now().toUtc(),
    );

    _recentResendResults.addLast(result);
    while (_recentResendResults.length > _recentResendResultCapacity) {
      _recentResendResults.removeFirst();
    }

    _emitEvent(
      ProxyEventType.queueResendAttempted,
      result.url,
      result.toMap(
        includeQuery: _config?.includeQueryInEvents ?? false,
      ),
    );
  }

  /// 状態通知パスの設定値を検証します。
  ///
  /// Throws:
  ///   * [ProxyStartException] パスとして使用できない値が指定された場合。
  void _validateStatusPath() {
    final configuredPath = _config?.statusPath.trim() ?? '';
    if (configuredPath.isEmpty) {
      return;
    }

    if (!configuredPath.startsWith('/')) {
      throw ProxyStartException(
        'statusPath must start with "/": $configuredPath',
        null,
      );
    }

    // shelf_router のパスパラメータ記法を含むと業務ルートを広く奪うため拒否する
    if (RegExp(r'[<>?#\s]').hasMatch(configuredPath)) {
      throw ProxyStartException(
        'statusPath must not contain "<", ">", "?", "#" or whitespace: '
        '$configuredPath',
        null,
      );
    }

    if (configuredPath == _healthCheckPath) {
      throw ProxyStartException(
        'statusPath must differ from healthCheckPath: $configuredPath',
        null,
      );
    }
  }

  /// 代替ページの自動復帰に関する設定値を検証します。
  ///
  /// Throws:
  ///   * [ProxyStartException] 監視間隔が 100 ミリ秒未満または 24 時間を超える
  ///     場合、または再送の完了を待つ上限時間が負の場合。
  void _validateAutoReloadSettings() {
    final config = _config;
    if (config == null) {
      return;
    }

    final pollInterval = config.autoReloadPollInterval;
    if (pollInterval < offlineRecoveryMinimumPollInterval ||
        pollInterval > offlineRecoveryMaximumPollInterval) {
      throw ProxyStartException(
        'autoReloadPollInterval must be between '
        '${offlineRecoveryMinimumPollInterval.inMilliseconds} milliseconds '
        'and ${offlineRecoveryMaximumPollInterval.inHours} hours: '
        '$pollInterval',
        null,
      );
    }

    if (config.autoReloadQueueWaitTimeout.isNegative) {
      throw ProxyStartException(
        'autoReloadQueueWaitTimeout must not be negative: '
        '${config.autoReloadQueueWaitTimeout}',
        null,
      );
    }
  }

  /// キャッシュの容量、隔離とドロップ履歴の上限と保持期間、要求本文とキューの
  /// 上限の設定を検証します。
  ///
  /// キャッシュ・隔離・ドロップ履歴の上限は 0 を上限なしとして受け付け、負の値は
  /// 拒否します。要求本文とキューの上限は決められた範囲の値だけを受け付けます。
  ///
  /// Throws:
  ///   * [ProxyStartException] 負の値、または範囲外の値が指定されている場合。
  void _validateRetentionSettings() {
    final config = _config;
    if (config == null) {
      return;
    }

    final limits = <String, int>{
      'cacheMaxSize': config.cacheMaxSize,
      'quarantineMaxCount': config.quarantineMaxCount,
      'quarantineMaxBytes': config.quarantineMaxBytes,
      'droppedRequestMaxCount': config.droppedRequestMaxCount,
      'quarantineResponseBodyMaxBytes': config.quarantineResponseBodyMaxBytes,
    };
    for (final entry in limits.entries) {
      if (entry.value < 0) {
        throw ProxyStartException(
          '${entry.key} must not be negative: ${entry.value}',
          null,
        );
      }
    }
    if (config.quarantineResponseBodyMaxBytes >
        _maxQuarantineResponseBodyBytes) {
      throw ProxyStartException(
        'quarantineResponseBodyMaxBytes must not exceed '
        '$_maxQuarantineResponseBodyBytes: '
        '${config.quarantineResponseBodyMaxBytes}',
        null,
      );
    }

    // 要求本文とキューの上限は、上限なしにすると端末の資源を使い切れるため
    // 0 を受け付けず、範囲で検証する
    final ranges = <String, ({int value, int min, int max})>{
      'maxRequestBodyBytes': (
        value: config.maxRequestBodyBytes,
        min: _minRequestBodyBytesLimit,
        max: _maxRequestBodyBytesLimit,
      ),
      'queueMaxCount': (
        value: config.queueMaxCount,
        min: _minQueueMaxCount,
        max: _maxQueueMaxCount,
      ),
      'queueMaxBytes': (
        value: config.queueMaxBytes,
        min: _minQueueMaxBytes,
        max: _maxQueueMaxBytes,
      ),
    };
    for (final entry in ranges.entries) {
      final range = entry.value;
      if (range.value < range.min || range.value > range.max) {
        throw ProxyStartException(
          '${entry.key} must be between ${range.min} and ${range.max}: '
          '${range.value}',
          null,
        );
      }
    }

    final retentions = <String, Duration>{
      'quarantineRetention': config.quarantineRetention,
      'droppedRequestRetention': config.droppedRequestRetention,
    };
    for (final entry in retentions.entries) {
      if (entry.value.isNegative) {
        throw ProxyStartException(
          '${entry.key} must not be negative: ${entry.value}',
          null,
        );
      }
    }
  }

  /// 復旧対象として扱える URL かどうかを返します。
  bool _isRecoverableProxyUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'http' || uri.host.isEmpty) {
      return false;
    }

    if (uri.host.toLowerCase() == _effectiveHost.toLowerCase()) {
      return true;
    }

    return _isLoopbackHost(uri.host) && _isLoopbackHost(_effectiveHost);
  }

  /// 復旧処理を開始します。実行中の場合は進行中の結果を共有します。
  Future<ProxyRecoveryResult> _beginRecovery({
    required Duration probeTimeout,
    required bool force,
    Duration? downtime,
    int? webResourceErrorCode,
    bool? isMainFrame,
  }) async {
    final pendingOperation = _recoveryOperation;
    if (pendingOperation != null) {
      return pendingOperation;
    }

    final operation = _runRecovery(
      probeTimeout: probeTimeout,
      force: force,
      downtime: downtime,
      webResourceErrorCode: webResourceErrorCode,
      isMainFrame: isMainFrame,
    );
    _recoveryOperation = operation;

    try {
      return await operation;
    } finally {
      _recoveryOperation = null;
    }
  }

  /// 稼働確認と再バインドの本体処理です。
  Future<ProxyRecoveryResult> _runRecovery({
    required Duration probeTimeout,
    required bool force,
    Duration? downtime,
    int? webResourceErrorCode,
    bool? isMainFrame,
  }) async {
    // 停止推定時間は呼び出し単位の値として扱い、他の復旧結果へ引き継がない
    final downtimeMs = downtime?.inMilliseconds;
    if (downtimeMs != null) {
      _lastDowntimeMs = downtimeMs;
    }

    if (!_isRunning || _config == null || _handler == null) {
      _lastRecoveryCause = ProxyRecoveryCause.notStarted;
      return ProxyRecoveryResult(
        cause: ProxyRecoveryCause.notStarted,
        port: _boundPort,
        downtimeMs: downtimeMs,
      );
    }

    if (!force && await probe(timeout: probeTimeout)) {
      _lastRecoveryCause = ProxyRecoveryCause.healthy;
      return ProxyRecoveryResult(
        cause: ProxyRecoveryCause.healthy,
        port: _boundPort,
        downtimeMs: downtimeMs,
      );
    }

    final previousPort = _boundPort;

    if (!_canAttemptRestart()) {
      const limitMessage = 'Restart attempts exceeded the configured limit';
      _lastRecoveryCause = ProxyRecoveryCause.recoveryFailed;
      _lastRecoveryError = limitMessage;

      final limitResult = ProxyRecoveryResult(
        cause: ProxyRecoveryCause.recoveryFailed,
        port: previousPort,
        downtimeMs: downtimeMs,
        error: StateError(limitMessage),
      );
      _emitRecoveryEvent(
        ProxyEventType.serverUnavailable,
        limitResult,
        previousPort,
        webResourceErrorCode: webResourceErrorCode,
        isMainFrame: isMainFrame,
      );
      return limitResult;
    }

    await _awaitRecoveryBackoff();
    _restartAttempts.add(DateTime.now());

    try {
      final newPort = await _rebindServer(priorPort: previousPort);
      _restartCount++;
      _consecutiveRecoveryFailures = 0;
      _lastRecoveryCause = ProxyRecoveryCause.socketDead;
      _lastRecoveryError = null;

      final recoveredResult = ProxyRecoveryResult(
        cause: ProxyRecoveryCause.socketDead,
        restarted: true,
        port: newPort,
        portChanged: previousPort != null && previousPort != newPort,
        downtimeMs: downtimeMs,
      );
      _emitRecoveryEvent(
        ProxyEventType.serverRecovered,
        recoveredResult,
        previousPort,
        webResourceErrorCode: webResourceErrorCode,
        isMainFrame: isMainFrame,
      );
      return recoveredResult;
    } catch (e) {
      _consecutiveRecoveryFailures++;
      _lastRecoveryCause = ProxyRecoveryCause.recoveryFailed;
      _lastRecoveryError = e.toString();

      final failedResult = ProxyRecoveryResult(
        cause: ProxyRecoveryCause.recoveryFailed,
        port: _boundPort,
        downtimeMs: downtimeMs,
        error: e,
      );
      _emitRecoveryEvent(
        ProxyEventType.serverUnavailable,
        failedResult,
        previousPort,
        webResourceErrorCode: webResourceErrorCode,
        isMainFrame: isMainFrame,
      );
      return failedResult;
    }
  }

  /// サーバのソケットのみを作り直します。
  ///
  /// キャッシュ、キュー、Cookie の永続化領域は閉じずに維持します。
  Future<int> _rebindServer({int? priorPort}) async {
    // 停止処理と同時に実行されないよう排他制御する
    await _lifecycleLock.acquire();
    try {
      final handler = _handler;
      if (handler == null || !_isRunning) {
        // ロック取得を待つ間に stop() が完了した場合は復旧を中止する
        throw ProxyStopException('Proxy was stopped during recovery', null);
      }

      final previousServer = _server;
      _server = null;
      if (previousServer != null) {
        try {
          await previousServer.close(force: true);
        } catch (_) {
          // OS 側で既に閉じられている場合は無視する
        }
      }

      final server = await _bindServer(handler, priorPort: priorPort);
      server.idleTimeout = _config!.serverIdleTimeout;
      _server = server;
      _boundPort = server.port;
      _knownProxyPorts.add(server.port);
      _isRunning = true;
      _startBackgroundTasks();

      return server.port;
    } finally {
      _lifecycleLock.release();
    }
  }

  /// 1 分あたりの再バインド上限に達していないかを返します。
  bool _canAttemptRestart() {
    final limit = _config?.maxRestartAttemptsPerMinute ?? 5;
    if (limit <= 0) {
      return false;
    }

    final threshold = DateTime.now().subtract(const Duration(minutes: 1));
    _restartAttempts.removeWhere((DateTime attemptedAt) {
      return attemptedAt.isBefore(threshold);
    });

    return _restartAttempts.length < limit;
  }

  /// 連続失敗回数に応じた待機を行います。
  Future<void> _awaitRecoveryBackoff() async {
    if (_consecutiveRecoveryFailures <= 0) {
      return;
    }

    final index = _consecutiveRecoveryFailures < _recoveryBackoffSeconds.length
        ? _consecutiveRecoveryFailures
        : _recoveryBackoffSeconds.length - 1;
    final waitSeconds = _recoveryBackoffSeconds[index];
    if (waitSeconds <= 0) {
      return;
    }

    await Future<void>.delayed(Duration(seconds: waitSeconds));
  }

  /// 稼働確認の実施結果を記録します。
  void _recordProbeResult(bool succeeded) {
    _lastProbeAt = DateTime.now();
    _lastProbeSucceeded = succeeded;
  }

  /// 復旧の実行制御に関する状態のみを初期化します。
  ///
  /// 停止時に呼び出し、診断値は次回起動まで保持します。
  void _resetRecoveryControlState() {
    _restartAttempts.clear();
    _consecutiveRecoveryFailures = 0;
    _knownProxyPorts.clear();
  }

  /// 復旧関連の状態と診断値をすべて初期化します。
  void _resetRecoveryState() {
    _resetRecoveryControlState();
    _restartCount = 0;
    _lastProbeAt = null;
    _lastProbeSucceeded = null;
    _lastRecoveryCause = null;
    _lastRecoveryError = null;
    _lastDowntimeMs = null;
  }

  /// 復旧結果をイベントとして発行します。
  void _emitRecoveryEvent(
    ProxyEventType type,
    ProxyRecoveryResult result,
    int? previousPort, {
    int? webResourceErrorCode,
    bool? isMainFrame,
  }) {
    _emitEvent(type, '', {
      'cause': result.cause.name,
      'previousPort': previousPort,
      'newPort': result.restarted ? result.port : null,
      'portChanged': result.portChanged,
      'downtimeMs': result.downtimeMs,
      'restartCount': _restartCount,
      'probeError': result.error?.toString(),
      if (webResourceErrorCode != null)
        'webResourceErrorCode': webResourceErrorCode,
      if (isMainFrame != null) 'isMainFrame': isMainFrame,
    });
  }

  /// 定期ヘルスチェックのタイマーを設定します。
  void _startHealthCheckTimer() {
    _healthCheckTimer?.cancel();
    _healthCheckTimer = null;

    final interval = _config?.healthCheckInterval ?? Duration.zero;
    if (interval <= Duration.zero) {
      return;
    }

    _healthCheckTimer = Timer.periodic(interval, (Timer timer) {
      // ignore: discarded_futures
      _runPeriodicHealthCheck();
    });
  }

  /// 定期ヘルスチェックを実行し、応答が無い場合は復旧を試みます。
  Future<void> _runPeriodicHealthCheck() async {
    if (!_isRunning || _recoveryOperation != null) {
      return;
    }

    await ensureRunning(probeTimeout: _periodicProbeTimeout);
  }

  /// 定期ヘルスチェックで使用する稼働確認タイムアウトを返します。
  ///
  /// 確認間隔に連動させ、500 ミリ秒以上 2 秒以下にクランプします。
  Duration get _periodicProbeTimeout {
    const minimumTimeout = Duration(milliseconds: 500);
    const maximumTimeout = Duration(seconds: 2);
    final interval = _config?.healthCheckInterval ?? Duration.zero;

    if (interval <= minimumTimeout) {
      return minimumTimeout;
    }
    if (interval >= maximumTimeout) {
      return maximumTimeout;
    }
    return interval;
  }

  /// 全キャッシュを即座に削除します。
  ///
  /// 起動の後に応答キャッシュを開いている間は、開き終わるのを待ってから
  /// 削除します（[cacheReady]）。開いている間に届いた応答の保存も、
  /// 終わるのを待ってから削除します。[ProxyConfig.encryptResponseCache] が
  /// `false` の場合は、削除の後に Box を圧縮します（フラッシュ上の物理的な
  /// 消去は保証しません）。
  ///
  /// Throws:
  ///   * [CacheOperationException] キャッシュ削除に失敗した場合。
  Future<void> clearCache() async {
    try {
      await _waitForCacheStore();
      await _cacheWriteLock.synchronized(() async {
        await _cacheStore?.clear();
        // 明示的な消去のため、平文の場合は消した記録をファイルに残さない
        await _cacheStore?.compactIfPlain();
        _cacheTotalBytes = null;
      });
      _emitEvent(ProxyEventType.cacheCleared, '', {});
    } catch (e) {
      throw CacheOperationException(
          'clear', 'キャッシュのクリアに失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 期限切れキャッシュのみを削除します。
  ///
  /// Expired状態のキャッシュエントリのみが削除対象となります。
  /// 応答キャッシュを開いている間は、開き終わるのを待ちます（[cacheReady]）。
  /// 1 時間ごとの定期処理からも呼びます。[ProxyConfig.encryptResponseCache] が
  /// `false` の場合は、削除した後に Box を圧縮します。
  ///
  /// Throws:
  ///   * [CacheOperationException] キャッシュ削除に失敗した場合。
  Future<void> clearExpiredCache() async {
    try {
      final keysToDelete = <String>[];

      final store = await _waitForCacheStore();
      if (store != null) {
        final keys = store.keys.toList(growable: false);
        for (var i = 0; i < keys.length; i++) {
          final key = keys[i];
          final entry = store.metadata(key as Object);
          if (entry != null) {
            if (_determineStatus(entry) == CacheStatus.expired) {
              keysToDelete.add(key as String);
            }
          }

          if (i % 200 == 0) {
            await Future.delayed(Duration.zero);
          }
        }

        if (keysToDelete.isNotEmpty) {
          // 保存と交互に進むと合計の控えがずれるため、ロックの中で消す。
          // 走査の後に保存し直された記録は、期限を確かめ直して残す
          await _cacheWriteLock.synchronized(() async {
            final store = _cacheStore;
            if (store == null || !store.isOpen) {
              return;
            }
            final expiredKeys = keysToDelete.where((key) {
              final entry = store.metadata(key);
              return entry != null &&
                  _determineStatus(entry) == CacheStatus.expired;
            }).toList(growable: false);
            await store.deleteAll(expiredKeys);
            if (expiredKeys.isNotEmpty) {
              await store.compactIfPlain();
            }
            _cacheTotalBytes = null;
          });
        }
      }
    } catch (e) {
      throw CacheOperationException(
          'clearExpired', '期限切れキャッシュの削除に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 特定URLのキャッシュを削除します。
  ///
  /// 応答キャッシュを開いている間は、開き終わるのを待ちます（[cacheReady]）。
  /// 開いている間に届いた応答の保存も、終わるのを待ってから削除します。
  /// [ProxyConfig.encryptResponseCache] が `false` の場合は、削除の後に Box を
  /// 圧縮します。
  ///
  /// [url] 削除対象のURL。正規化されてからハッシュ化されます。
  ///
  /// Throws:
  ///   * [ArgumentError] 無効なURLが指定された場合。
  ///   * [CacheOperationException] キャッシュ削除に失敗した場合。
  Future<void> clearCacheForUrl(String url) async {
    if (url.isEmpty || url.trim().isEmpty) {
      throw ArgumentError('URLは空または空白のみにはできません');
    }

    try {
      final normalizedUrl = _normalizeUrl(url);
      final cacheKey = _generateCacheKey(normalizedUrl);
      await _waitForCacheStore();
      await _cacheWriteLock.synchronized(() async {
        await _cacheStore?.delete(cacheKey);
        await _cacheStore?.compactIfPlain();
        _cacheTotalBytes = null;
      });
    } catch (e) {
      throw CacheOperationException(
          'clearForUrl', 'URLのキャッシュ削除に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// キャッシュエントリの一覧を取得します。
  ///
  /// 応答キャッシュを開いている間は、開き終わるのを待ちます（[cacheReady]）。
  ///
  /// [limit] 取得する最大エントリ数。省略した場合は上限を設けず、
  ///     [offset] 以降のエントリをすべて返します。
  /// [offset] スキップするエントリ数。省略した場合は 0 です。
  ///
  /// Returns: キャッシュエントリの一覧。
  ///
  /// Throws:
  ///   * [CacheOperationException] キャッシュ一覧の取得に失敗した場合。
  Future<List<CacheEntry>> getCacheList({int? limit, int? offset}) async {
    try {
      final entries = <CacheEntry>[];
      final store = await _waitForCacheStore();
      final keys = store?.keys.toList() ?? [];

      final startIndex = offset ?? 0;
      final endIndex = limit != null
          ? (startIndex + limit).clamp(0, keys.length)
          : keys.length;

      for (int i = startIndex; i < endIndex; i++) {
        final key = keys[i];
        final data = store!.metadata(key as Object);
        if (data != null) {
          entries.add(_mapToCacheEntry(data));
        }
      }

      return entries;
    } catch (e) {
      throw CacheOperationException(
          'getCacheList', 'キャッシュリストの取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// キャッシュの統計情報を取得します。
  ///
  /// 応答キャッシュを開いている間は、開き終わるのを待ちます（[cacheReady]）。
  ///
  /// Returns: キャッシュのサイズやヒット率などの統計情報。
  ///
  /// Throws:
  ///   * [CacheOperationException] 統計情報の取得に失敗した場合。
  Future<CacheStats> getCacheStats() async {
    try {
      int totalEntries = 0;
      int freshEntries = 0;
      int staleEntries = 0;
      int expiredEntries = 0;
      int totalSize = 0;

      final store = await _waitForCacheStore();
      if (store != null) {
        for (final key in store.keys) {
          final entry = store.metadata(key as Object);
          if (entry != null) {
            totalEntries++;
            totalSize += (entry['sizeBytes'] as int? ?? 0);

            switch (_determineStatus(entry)) {
              case CacheStatus.fresh:
                freshEntries++;
              case CacheStatus.stale:
                staleEntries++;
              case CacheStatus.expired:
                expiredEntries++;
            }
          }
        }
      }

      final hitRate = _totalRequests > 0 ? _cacheHits / _totalRequests : 0.0;
      final staleUsageRate = _cacheHits > 0 ? staleEntries / _cacheHits : 0.0;

      return CacheStats(
        totalEntries: totalEntries,
        freshEntries: freshEntries,
        staleEntries: staleEntries,
        expiredEntries: expiredEntries,
        totalSize: totalSize,
        hitRate: hitRate,
        staleUsageRate: staleUsageRate,
      );
    } catch (e) {
      throw CacheOperationException(
          'getStats', 'キャッシュ統計情報の取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 指定したパス一覧でキャッシュの事前ウォームアップを実行します。
  ///
  /// [start] はこのメソッドを自動では呼びません。認証が必要な資源も
  /// 取得できるよう、利用側が必要な時点で呼び出します。
  ///
  /// 応答キャッシュを開いている間は、開き終わるのを待ってから取得を始めます
  /// （[cacheReady]）。この待ち時間は [timeout] の対象外で、0.21.0 以前から
  /// 更新した直後の移行中は数十秒かかることがあります。
  ///
  /// [paths] ウォームアップ対象の相対パス一覧。省略した場合は
  ///   [ProxyConfig.startupPaths] を使用します。
  /// [timeout] 各リクエストの締め切り秒数。省略時は
  ///   [ProxyConfig.requestTimeout] を使用します。
  /// [maxConcurrency] 同時実行する最大リクエスト数。
  /// [followReferences] 取得した HTML や CSS が参照する資源も続けて取得する
  ///   場合は `true`。HTML からは `<script src>`、`<link href>`、`<img src>`
  ///   と `<style>` 要素内の `url()` / `@import` を 1 段だけ辿り、CSS からは
  ///   `url()` / `@import` を続けて辿ります（最大 4 段）。対象は同一 origin と
  ///   [ProxyConfig.mirroredOrigins] に列挙した origin です。既定は `false` で
  ///   指定したパスだけを取得します。
  /// [onProgress] 進捗状態を通知するコールバック関数。
  /// [onError] エラー発生時に呼ばれるコールバック関数。
  ///
  /// Returns: ウォームアップ結果の一覧。
  ///
  /// Throws:
  ///   * [WarmupException] ウォームアップ処理でエラーが発生した場合。
  Future<WarmupResult> warmupCache({
    List<String>? paths,
    int? timeout,
    int? maxConcurrency,
    bool followReferences = false,
    WarmupProgressCallback? onProgress,
    WarmupErrorCallback? onError,
  }) async {
    final targetPaths = paths ?? _config?.startupPaths ?? [];
    if (targetPaths.isEmpty) {
      return WarmupResult(
        successCount: 0,
        failureCount: 0,
        totalDuration: Duration.zero,
        entries: [],
      );
    }

    // 取得した応答を保存し終えてから返すため、開き終わってから取得を始める
    // （開いている間の応答は預けるだけで、完了の時点で保存されていない）
    await _waitForCacheStore();
    final startTime = DateTime.now();
    final entries = <WarmupEntry>[];

    try {
      final semaphore = Semaphore(maxConcurrency ?? 10);
      // 同じ資源を二度取得しないよう、要求済みのパスを覚えておく
      final requestedPaths = <String>{};
      var completed = 0;
      var total = targetPaths.length;

      /// 1 パス分を取得し、進捗を通知します。
      Future<({WarmupEntry entry, List<String> references})> run(
        String path,
        String? referencedFrom,
      ) async {
        await semaphore.acquire(timeout: const Duration(seconds: 30));
        try {
          return await _warmupSinglePath(
            path: path,
            timeout: timeout,
            followReferences: followReferences,
            // HTML は直接指定したものだけを辿り、参照先の別ページへ広げない
            followHtmlReferences: referencedFrom == null,
            referencedFrom: referencedFrom,
            onError: onError,
          );
        } finally {
          semaphore.release();
          completed++;
          // 成功・失敗問わず進捗コールバックを呼ぶ
          onProgress?.call(completed, total);
        }
      }

      for (final path in targetPaths) {
        requestedPaths.add(_normalizeWarmupPath(path));
      }

      final results = await Future.wait(
        targetPaths.map((path) => run(path, null)),
      );
      entries.addAll(results.map((result) => result.entry));

      if (followReferences) {
        // 直前の段で取得した資源を参照元として、次の段を取得する
        var sourcePaths = targetPaths;
        var sourceResults = results;
        for (var depth = 1; depth <= _maxWarmupReferenceDepth; depth++) {
          // 参照元ごとに、まだ取得していないパスだけを集める
          final referenceTargets = <({String path, String referencedFrom})>[];
          for (var index = 0; index < sourceResults.length; index++) {
            for (final reference in sourceResults[index].references) {
              if (requestedPaths.add(_normalizeWarmupPath(reference))) {
                referenceTargets.add((
                  path: reference,
                  referencedFrom: sourcePaths[index],
                ));
              }
            }
          }

          if (referenceTargets.isEmpty) {
            break;
          }

          total += referenceTargets.length;
          final referenceResults = await Future.wait(
            referenceTargets
                .map((target) => run(target.path, target.referencedFrom)),
          );
          entries.addAll(referenceResults.map((result) => result.entry));

          sourcePaths = referenceTargets
              .map((target) => target.path)
              .toList(growable: false);
          sourceResults = referenceResults;
        }
      }

      final successCount = entries.where((entry) => entry.success).length;

      return WarmupResult(
        successCount: successCount,
        failureCount: entries.length - successCount,
        totalDuration: DateTime.now().difference(startTime),
        entries: entries,
      );
    } catch (e) {
      throw WarmupException(
          'ウォームアップに失敗しました: $e', entries, e is Exception ? e : null);
    }
  }

  /// ウォームアップ 1 件分を実行します。
  ///
  /// [path] 取得するパス。
  /// [timeout] 締め切り秒数。
  /// [followReferences] 参照資源を抽出する場合は `true`。
  /// [followHtmlReferences] HTML からも参照資源を抽出する場合は `true`。
  ///   `false` の場合は CSS からだけ抽出します。
  /// [referencedFrom] 参照元のパス。直接指定した場合は `null`。
  /// [onError] エラー発生時に呼ばれるコールバック関数。
  ///
  /// Returns: 結果と、続けて取得すべき参照パス一覧。
  Future<({WarmupEntry entry, List<String> references})> _warmupSinglePath({
    required String path,
    required int? timeout,
    required bool followReferences,
    required bool followHtmlReferences,
    required String? referencedFrom,
    WarmupErrorCallback? onError,
  }) async {
    final entryStartTime = DateTime.now();

    // 上流断を検知済みの間は待たせず、復帰確認に判定を委ねる
    if (_isRunning && !_isUpstreamReachable) {
      onError?.call(path, _upstreamUnreachableWarmupMessage);
      return (
        entry: WarmupEntry(
          path: path,
          success: false,
          statusCode: null,
          errorMessage: _upstreamUnreachableWarmupMessage,
          duration: DateTime.now().difference(entryStartTime),
          referencedFrom: referencedFrom,
        ),
        references: const <String>[],
      );
    }

    try {
      // 取得している間にログインが始まったり持ち主が変わったりした場合に、
      // 別の利用者の応答として保存しないよう、取得前の持ち主を控える
      final cacheOwner = _captureCacheOwner();
      final fetched = await _fetchFromUpstream(path, timeout: timeout);
      final response = fetched.response;

      // 上流が応答した以上は到達可能とみなし、遮断中なら解除する
      if (_isRunning) {
        _recordUpstreamSuccess();
      }

      var references = const <String>[];
      if (response.statusCode == HttpStatus.ok) {
        final upstreamUri = _buildUpstreamUriFromParts(path: path);
        final cacheKey = _generateCacheKey(upstreamUri.toString());
        await _cacheResponseBytes(
          cacheKey,
          response.statusCode,
          response.headers,
          response.bodyBytes,
          eventUrl: upstreamUri.toString(),
          sentCookies: fetched.sentCookies,
          cacheOwner: cacheOwner,
          // ウォームアップも同じ判定で保存し、転送経路と挙動を揃える
          allowNoStore: _resolveForceCacheAllowance(
            path: path,
            requestHeaders: const {},
            responseHeaders: response.headers,
            eventUrl: upstreamUri.toString(),
          ),
        );

        if (followReferences) {
          references = _extractWarmupReferences(
            response: response,
            baseUri: upstreamUri,
            includeHtml: followHtmlReferences,
          );
        }
      }

      return (
        entry: WarmupEntry(
          path: path,
          success: true,
          statusCode: response.statusCode,
          errorMessage: null,
          duration: DateTime.now().difference(entryStartTime),
          referencedFrom: referencedFrom,
        ),
        references: references,
      );
    } catch (e) {
      // 画面操作が無い状況でも上流断を検知できるよう、判定材料に含める。
      // 停止中は復帰確認を予約できないため数えない。
      if (_isRunning && _shouldCountUpstreamFailure(e)) {
        _recordUpstreamFailure();
      }

      onError?.call(path, e.toString());
      return (
        entry: WarmupEntry(
          path: path,
          success: false,
          statusCode: null,
          errorMessage: e.toString(),
          duration: DateTime.now().difference(entryStartTime),
          referencedFrom: referencedFrom,
        ),
        references: const <String>[],
      );
    }
  }

  /// ウォームアップ対象のパスを重複判定用に正規化します。
  ///
  /// [path] 正規化するパス。
  ///
  /// Returns: 先頭に `/` を持つパス。
  String _normalizeWarmupPath(String path) {
    final trimmedPath = path.trim();
    if (trimmedPath.isEmpty) {
      return '/';
    }
    return trimmedPath.startsWith('/') ? trimmedPath : '/$trimmedPath';
  }

  /// ウォームアップした HTML または CSS から取得対象の参照資源を抽出します。
  ///
  /// HTML は `<script src>`、`<link href>`、`<img src>` と `<style>` 要素内の
  /// `url()` / `@import` を、CSS は `url()` / `@import` を対象とします。実行時に
  /// JavaScript が組み立てる URL には届かないため、最善努力の抽出です。
  /// ミラー対象 origin の資源は中継用のパスとして返します。
  ///
  /// [response] 取得した応答。
  /// [baseUri] 相対 URL の解決に使う上流 URI。
  /// [includeHtml] HTML からも抽出する場合は `true`。
  ///
  /// Returns: 取得すべきパスの一覧。対象の種類でない場合は空。
  List<String> _extractWarmupReferences({
    required http.Response response,
    required Uri baseUri,
    required bool includeHtml,
  }) {
    final contentType =
        (_getHeaderValueIgnoreCase(response.headers, 'content-type') ?? '')
            .toLowerCase();
    final isHtml = includeHtml && contentType.contains('text/html');
    final isCss = contentType.contains('text/css');
    if (!isHtml && !isCss) {
      return const <String>[];
    }

    final String body;
    try {
      body = utf8.decode(response.bodyBytes, allowMalformed: true);
    } catch (_) {
      return const <String>[];
    }

    final references = <String>{};

    /// 抽出した URL を取得用のパスへ変換して加えます。
    void addReference(String? rawUrl) {
      if (rawUrl == null || rawUrl.trim().isEmpty) {
        return;
      }

      final resolved = _resolveWarmupReference(rawUrl.trim(), baseUri);
      if (resolved != null) {
        references.add(resolved);
      }
    }

    if (isCss) {
      _extractCssReferenceUrls(body).forEach(addReference);
      return references.toList(growable: false);
    }

    final html = body;
    for (final styleMatch in _styleElementPattern.allMatches(html)) {
      _extractCssReferenceUrls(styleMatch.group(2) ?? '').forEach(addReference);
    }

    for (final tagMatch in _referenceTagPattern.allMatches(html)) {
      final tagName = (tagMatch.group(1) ?? '').toLowerCase();
      final attributes = tagMatch.group(2) ?? '';

      // canonical や alternate は資源ではなく別ページを指すため取得しない
      if (tagName == 'link' && !_isResourceLinkTag(attributes)) {
        continue;
      }

      for (final urlMatch in _referenceUrlPattern.allMatches(attributes)) {
        addReference(
          urlMatch.group(1) ?? urlMatch.group(2) ?? urlMatch.group(3),
        );
      }
    }

    return references.toList(growable: false);
  }

  /// CSS 本文から参照 URL を抽出します。
  ///
  /// `url()` と `@import` を対象とし、コメント内の URL は含めません。
  /// 書き換えと同じ正規表現を使い、書き換えた資源をウォームアップの対象から
  /// 漏らさないようにします。
  ///
  /// [css] CSS 本文。
  ///
  /// Returns: 書かれていた URL の一覧。前後の空白は取り除いていません。
  Iterable<String> _extractCssReferenceUrls(String css) {
    return _cssReferencePattern
        .allMatches(css)
        .map(_cssReferenceUrlOf)
        .whereType<String>();
  }

  /// CSS の参照照合の一致から URL を取り出します。
  ///
  /// [match] [_cssReferencePattern] の一致。
  ///
  /// Returns: 書かれていた URL。コメントに一致した場合は `null`。
  String? _cssReferenceUrlOf(Match match) {
    return match.group(1) ??
        match.group(2) ??
        match.group(3) ??
        match.group(4) ??
        match.group(5);
  }

  /// `<link>` が資源を指しているかどうかを返します。
  ///
  /// `canonical` や `alternate` は別ページを指すため、ウォームアップの
  /// 対象から外します。`rel` が無い場合も対象にしません。
  ///
  /// [attributes] タグの属性部分。
  ///
  /// Returns: 資源を指す `rel` の場合は `true`。
  bool _isResourceLinkTag(String attributes) {
    final relMatch = _linkRelPattern.firstMatch(attributes);
    final rel = (relMatch?.group(1) ?? relMatch?.group(2) ?? relMatch?.group(3))
        ?.toLowerCase();
    if (rel == null || rel.trim().isEmpty) {
      return false;
    }

    return rel
        .split(RegExp(r'\s+'))
        .any((value) => _resourceLinkRelations.contains(value));
  }

  /// 参照 URL をウォームアップ用のパスへ変換します。
  ///
  /// 設定済み origin とミラー対象 origin の資源を対象とし、それ以外の別
  /// origin や `data:` などの取得対象にならない URL は除外します。
  ///
  /// [rawUrl] HTML に書かれていた URL。
  /// [baseUri] 相対 URL の解決に使う上流 URI。
  ///
  /// Returns: 取得に使うクエリを含むパス。対象外の場合は `null`。
  String? _resolveWarmupReference(String rawUrl, Uri baseUri) {
    if (_isNonFetchableReferenceUrl(rawUrl)) {
      return null;
    }

    final Uri resolved;
    try {
      resolved = baseUri.resolve(rawUrl);
    } catch (_) {
      return null;
    }

    // ミラー対象は中継用のパスで取得する。書き換えた資源と同じ判定を使い、
    // 画面が読み込む URL とウォームアップの対象を一致させる。
    if (!_isSameOriginAsConfiguredOrigin(resolved)) {
      return _buildMirroredProxyPath(resolved);
    }

    if (resolved.scheme != baseUri.scheme ||
        resolved.host != baseUri.host ||
        resolved.port != baseUri.port) {
      return null;
    }

    // upstream の path 接頭辞を含めたままだと二重に付与されるため取り除く
    final originPath = _configuredOriginUri?.path ?? '';
    final strippedPath =
        _stripConfiguredOriginPathPrefix(resolved.path, originPath);
    if (strippedPath == null) {
      return null;
    }

    return resolved.query.isEmpty
        ? strippedPath
        : '$strippedPath?${resolved.query}';
  }

  /// 保存されているCookieの一覧を取得します。
  ///
  /// [domain] 特定ドメインのCookieのみを取得したい場合に指定。
  ///
  /// Returns: Cookie情報の一覧。
  ///
  /// Throws:
  ///   * [CookieOperationException] Cookieの取得に失敗した場合。暗号化した
  ///     保存領域を使えない場合は、[StorageIntegrityException] を cause に持ちます。
  Future<List<CookieInfo>> getCookies({String? domain}) async {
    try {
      await _ensureCookieStorageInitialized();
      final cookies = <CookieInfo>[];

      if (_cookieBox != null) {
        int idx = 0;
        for (final key in _cookieBox!.keys) {
          final data = _cookieBox!.get(key) as Map?;
          if (data != null) {
            final cookieInfo = _mapToCookieInfo(data);
            if (domain == null || cookieInfo.domain == domain) {
              cookies.add(cookieInfo);
            }
          }

          // 大量のCookieを処理する場合にUIをブロックしないよう一時的にyield
          idx++;
          if (idx % 50 == 0) {
            await Future.delayed(Duration.zero);
          }
        }
      }

      return cookies;
    } catch (e) {
      throw CookieOperationException(
          'get', 'Cookieの取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 指定 URL に送信すべき Cookie ヘッダ値を取得します。
  ///
  /// [url] は送信対象の絶対 URL です。
  ///
  /// Returns: `Cookie` ヘッダ値。送信対象 Cookie が無い場合は `null`。
  ///
  /// Throws:
  ///   * [ArgumentError] URL が空または絶対 URL ではない場合。
  ///   * [CookieOperationException] Cookie ヘッダ生成に失敗した場合。暗号化した
  ///     保存領域を使えない場合は、[StorageIntegrityException] を cause に持ちます。
  Future<String?> getCookieHeaderForUrl(String url) async {
    if (url.trim().isEmpty) {
      throw ArgumentError('URL must not be empty');
    }

    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError('URL must be an absolute URL: $url');
    }
    if (!_isSameOriginAsConfiguredOrigin(uri)) {
      throw ArgumentError(
        'URL must match configured origin: $url',
      );
    }

    try {
      return await _buildCookieHeaderForUri(uri);
    } catch (e) {
      throw CookieOperationException(
        'getHeader',
        'Cookie ヘッダの生成に失敗しました: $e',
        e is Exception ? e : null,
      );
    }
  }

  /// 指定 URL を upstream URL として解決します。
  ///
  /// [url] は解決対象の絶対 URL です。
  /// proxy URL または設定済み origin と同一 origin の URL を受け付けます。
  ///
  /// Returns: 解決できた upstream URL。解決不能な場合は `null`。
  Uri? tryResolveUpstreamUrl(String url) {
    final resolution = resolveNavigationTarget(targetUrl: url);
    return switch (resolution.disposition) {
      ProxyNavigationDisposition.inWebView => resolution.upstreamUri,
      _ => null,
    };
  }

  /// WebView 遷移前に target URL を解決します。
  ///
  /// [targetUrl] は遷移先候補の URL です。
  /// [sourceUrl] は相対 URL を解決するための基準 URL です。
  ///
  /// Returns: upstream URL、proxy URL、判定理由を含む解決結果。
  ProxyNavigationResolution resolveNavigationTarget({
    required String targetUrl,
    String? sourceUrl,
  }) {
    return _resolveNavigationTargetInternal(
      targetUrl: targetUrl,
      sourceUrl: sourceUrl,
    );
  }

  /// WebView の main frame 遷移向けに推奨アクションを返します。
  ///
  /// [targetUrl] は遷移先候補の URL です。
  /// [sourceUrl] は相対 URL を解決するための基準 URL です。
  ///
  /// Returns: delegate で利用できる推奨アクションと補助 URI を含む結果。
  ProxyWebViewNavigationRecommendation recommendMainFrameNavigation({
    required String targetUrl,
    String? sourceUrl,
  }) {
    return _recommendWebViewNavigation(
      targetUrl: targetUrl,
      sourceUrl: sourceUrl,
      allowInPlace: true,
    );
  }

  /// WebView の新規 window 遷移向けに推奨アクションを返します。
  ///
  /// [targetUrl] は遷移先候補の URL です。
  /// [sourceUrl] は相対 URL を解決するための基準 URL です。
  ///
  /// Returns: delegate で利用できる推奨アクションと補助 URI を含む結果。
  ProxyWebViewNavigationRecommendation recommendNewWindowNavigation({
    required String targetUrl,
    String? sourceUrl,
  }) {
    return _recommendWebViewNavigation(
      targetUrl: targetUrl,
      sourceUrl: sourceUrl,
      allowInPlace: false,
    );
  }

  /// 外部から取得した Cookie を復元します。
  ///
  /// start 前でも呼び出せ、復元済み Cookie は起動後の上流リクエストに利用されます。
  ///
  /// [ProxyConfig.queueOwnerResolver] を指定して起動している場合（停止した
  /// 後を含む）は、Cookie を差し替えるとセッションの利用者が変わり得るため、
  /// ログインと同じく扱います（doc/specs.ja.md【5】の「送信待ちの持ち主」）。
  ///
  /// * Cookie を保存し終えて持ち主を決めるまで、キューから新しく送りません。
  ///   既に送り始めていた要求は、本文を送る直前に中断し、後で送り直します。
  /// * [queueOwnerId] を指定した場合は、その利用者を現在の持ち主にし、
  ///   一時停止していたキューを再開します。
  /// * [queueOwnerId] を指定しない場合（`null` か空文字列）は、正体の分からない
  ///   利用者に変わったものとして、キューを [QueuePauseReason.ownerUnresolved]
  ///   で一時停止します。前の持ち主の要求は捨てません。
  /// * Cookie の保存に失敗した場合も、一部が保存された可能性があるため、
  ///   [QueuePauseReason.ownerUnresolved] で一時停止します。
  /// * 並行したログインとの順番待ちを上限時間内に取得できない場合は、
  ///   Cookie だけを保存し、持ち主を決めずに
  ///   [QueuePauseReason.ownerUnresolved] で一時停止します。
  ///
  /// [ProxyConfig.queueOwnerResolver] を指定していない場合と、一度も起動して
  /// いない間（判定関数の有無が分からない間）は、0.25.0 と同じく Cookie を
  /// 保存するだけで、[queueOwnerId] は使いません。持ち主を使う場合は、
  /// [start] の後に呼び出してください。
  ///
  /// 呼び出す前にキューから送り始めた要求の応答の `Set-Cookie` は、判定
  /// 関数の有無を問わず保存しません（doc/specs.ja.md【5】の「キューの応答の
  /// Set-Cookie」）。
  ///
  /// [entries] 復元対象の Cookie 一覧。
  /// [queueOwnerId] 復元するセッションの利用者の識別子。
  ///   [ProxyConfig.queueOwnerResolver] が返す値と同じ形にしてください。
  ///   そのままは保存せず、HMAC-SHA256 だけを保存します。
  ///
  /// Throws:
  ///   * [CookieOperationException] Cookie の復元に失敗した場合。暗号化した
  ///     保存領域を使えない場合は、[StorageIntegrityException] を cause に持ちます。
  Future<void> restoreCookies(
    Iterable<CookieRestoreEntry> entries, {
    String? queueOwnerId,
  }) async {
    // 応答を待っているキューの再送が、前のセッションの Cookie を書き戻さない
    // よう、書き換える前と後に知らせる。復元の途中で送り始めた再送も、
    // 復元前の Cookie で送った可能性があるため
    _cookieJarResetGeneration++;
    try {
      await _restoreCookieJar(entries, queueOwnerId: queueOwnerId);
    } finally {
      _cookieJarResetGeneration++;
    }
  }

  /// [restoreCookies] の本体です。Cookie を Cookie Jar へ保存し、
  /// [ProxyConfig.queueOwnerResolver] を指定している場合は持ち主を決めます。
  ///
  /// [entries] 復元対象の Cookie 一覧。
  /// [queueOwnerId] 復元するセッションの利用者の識別子。
  ///
  /// Returns: 保存し終えると完了する Future。
  ///
  /// Throws:
  ///   * [CookieOperationException] Cookie の復元に失敗した場合。
  Future<void> _restoreCookieJar(
    Iterable<CookieRestoreEntry> entries, {
    String? queueOwnerId,
  }) async {
    if (_config?.queueOwnerResolver == null) {
      try {
        await _ensureCookieStorageInitialized();
        await _persistRestoredCookies(entries);
      } catch (e) {
        throw _restoreCookiesFailure(e);
      }
      return;
    }

    try {
      await _ensureCookieStorageInitialized();
    } catch (e) {
      throw _restoreCookiesFailure(e);
    }

    // ログインと同じく、持ち主を決めるまでキューから送らない
    _queueOwnerGateCount++;
    _queueOwnerGateGeneration++;
    try {
      // Cookie を保存してから持ち主を保存するまでに終了した場合に備える
      await _persistQueueOwner();
      try {
        await _queueOwnerLock.synchronized(() async {
          // ロックの外で Cookie が書かれた場合は、持ち主を決めない
          final cookieWriteGeneration = _outOfLockCookieWriteGeneration;
          try {
            await _persistRestoredCookies(entries);
          } catch (e) {
            // 一部の Cookie だけが新しい利用者に変わった可能性がある
            await _pauseQueueForUnresolvedOwner();
            throw _restoreCookiesFailure(e);
          }

          final key = _storageEncryptionKey;
          if (queueOwnerId == null || queueOwnerId.isEmpty || key == null) {
            await _pauseQueueForUnresolvedOwner();
            return;
          }
          await _storageTestHooks?.beforeQueueOwnerDecided?.call();
          if (_outOfLockCookieWriteGeneration != cookieWriteGeneration) {
            await _pauseQueueForUnresolvedOwner();
            return;
          }
          _currentQueueOwner = _queueOwnerDigest(queueOwnerId, key);
          if (!await _persistQueueOwner()) {
            // 保存できないと、起動し直した後に前の持ち主として送ってしまう
            await _pauseQueueForUnresolvedOwner();
            return;
          }
          if (_outOfLockCookieWriteGeneration != cookieWriteGeneration) {
            await _pauseQueueForUnresolvedOwner();
            return;
          }
          _resumeQueueAfterAuthentication();
        }, timeout: _storageLockTimeout);
      } on TimeoutException {
        // 他のログインと順序をそろえられないため、Cookie は保存するが、
        // 持ち主は決めずに一時停止する。ロックを持っている側が、この Cookie
        // と食い違う持ち主を決めないよう、書く前に知らせる
        _outOfLockCookieWriteGeneration++;
        try {
          await _persistRestoredCookies(entries);
        } catch (e) {
          await _pauseQueueForUnresolvedOwner();
          throw _restoreCookiesFailure(e);
        }
        await _pauseQueueForUnresolvedOwner();
      }
    } finally {
      await _leaveQueueOwnerGate();
    }
  }

  /// 復元する Cookie を Cookie Jar へ保存します。
  ///
  /// [entries] 復元対象の Cookie 一覧。
  Future<void> _persistRestoredCookies(
    Iterable<CookieRestoreEntry> entries,
  ) async {
    await _storageTestHooks?.beforeCookieStoreChanged?.call();
    final restoredAt = DateTime.now();
    final cookieRecords = entries
        .map((entry) => entry.toCookieRecord(restoredAt: restoredAt))
        .toList(growable: false);

    await _persistCookieRecords(cookieRecords, now: restoredAt.toUtc());
  }

  /// Cookie の復元に失敗したことを表す例外を作ります。
  ///
  /// [error] 発生した例外。
  ///
  /// Returns: [restoreCookies] が送出する例外。
  CookieOperationException _restoreCookiesFailure(Object error) {
    if (error is CookieOperationException) {
      return error;
    }
    return CookieOperationException(
      'restore',
      'Cookie の復元に失敗しました: $error',
      error is Exception ? error : null,
    );
  }

  /// 指定 URI が設定済み origin と同一 origin かどうかを返します。
  ///
  /// [targetUri] は検証対象の URI です。
  /// 戻り値は同一 origin の場合に `true` です。
  bool _isSameOriginAsConfiguredOrigin(Uri targetUri) {
    final originUri = _configuredOriginUri;
    if (originUri == null) {
      return false;
    }

    return originUri.scheme.toLowerCase() == targetUri.scheme.toLowerCase() &&
        originUri.host.toLowerCase() == targetUri.host.toLowerCase() &&
        _effectivePort(originUri) == _effectivePort(targetUri);
  }

  /// 設定済み origin を URI として返します。
  Uri? get _configuredOriginUri {
    final configuredOrigin = _config?.origin ?? '';
    if (configuredOrigin.isEmpty) {
      return null;
    }

    final originUri = Uri.tryParse(configuredOrigin);
    if (originUri == null || !originUri.hasScheme || originUri.host.isEmpty) {
      return null;
    }
    return originUri;
  }

  /// URI の実効ポート番号を返します。
  int _effectivePort(Uri uri) {
    if (uri.hasPort) {
      return uri.port;
    }
    return _defaultPortForScheme(uri.scheme);
  }

  /// スキームの既定ポート番号を返します。
  ///
  /// [scheme] 判定するスキーム。
  ///
  /// Returns: 既定ポート。HTTP(S) 以外は `-1`。
  int _defaultPortForScheme(String scheme) {
    return switch (scheme.toLowerCase()) {
      'https' => 443,
      'http' => 80,
      _ => -1,
    };
  }

  /// 保存されているCookieを削除します。
  ///
  /// [ProxyConfig.queueOwnerResolver] を指定して起動している場合（停止した
  /// 後を含む）、すべてを削除するか、設定済み origin のホストに送られる
  /// ドメインを削除すると、セッションの利用者が分からなくなるため、キューを
  /// [QueuePauseReason.ownerUnresolved] で一時停止します。前の持ち主の要求は
  /// 捨てません（doc/specs.ja.md【5】の「送信待ちの持ち主」）。削除に失敗
  /// した場合も、一部を削除した可能性があるため一時停止します。
  ///
  /// 呼び出す前にキューから送り始めた要求の応答の `Set-Cookie` は、判定
  /// 関数の有無を問わず保存しません（doc/specs.ja.md【5】の「キューの応答の
  /// Set-Cookie」）。
  ///
  /// [domain] 特定ドメインのCookieのみを削除したい場合に指定。省略時は全Cookieを削除。
  ///
  /// Throws:
  ///   * [CookieOperationException] Cookieの削除に失敗した場合。暗号化した
  ///     保存領域を使えない場合は、[StorageIntegrityException] を cause に持ちます。
  Future<void> clearCookies({String? domain}) async {
    // 応答を待っているキューの再送が、削除した Cookie を書き戻さないよう、
    // 削除する前に知らせる
    _cookieJarResetGeneration++;
    // 設定済み origin のセッションが変わる場合は、送信待ちの持ち主が分からなくなる
    final changesOriginSession = _config?.queueOwnerResolver != null &&
        (domain == null || _isCookieDomainForConfiguredOrigin(domain));
    try {
      await _clearCookieRecords(domain);
    } finally {
      // 削除の途中で送り始めた再送も、削除前の Cookie で送った可能性がある
      _cookieJarResetGeneration++;
      if (changesOriginSession) {
        await _pauseQueueForUnresolvedOwner();
      }
    }
  }

  /// Cookie のドメインが、設定済み origin のホストへ送られるものかを返します。
  ///
  /// [domain] Cookie のドメイン。先頭の `.` と大文字小文字は区別しません。
  ///
  /// Returns: 設定済み origin のホストと一致するか、そのホストを含む上位の
  ///   ドメインの場合は `true`。
  bool _isCookieDomainForConfiguredOrigin(String domain) {
    final host = _configuredOriginUri?.host.toLowerCase();
    if (host == null || host.isEmpty) {
      return false;
    }
    var normalized = domain.trim().toLowerCase();
    if (normalized.startsWith('.')) {
      normalized = normalized.substring(1);
    }
    if (normalized.isEmpty) {
      return false;
    }
    return host == normalized || host.endsWith('.$normalized');
  }

  /// 保存されている Cookie を削除します。
  ///
  /// [domain] 削除するドメイン。`null` の場合はすべて削除します。
  ///
  /// Throws:
  ///   * [CookieOperationException] 削除に失敗した場合。
  Future<void> _clearCookieRecords(String? domain) async {
    try {
      await _storageTestHooks?.beforeCookieStoreChanged?.call();
      await _ensureCookieStorageInitialized();
      if (_cookieBox != null) {
        if (domain == null) {
          // 全Cookieを削除
          await _cookieBox!.clear();
        } else {
          // 特定ドメインのCookieを削除
          final keysToDelete = <String>[];
          for (final key in _cookieBox!.keys) {
            final data = _cookieBox!.get(key) as Map?;
            if (data != null && data['domain'] == domain) {
              keysToDelete.add(key as String);
            }
          }

          for (final key in keysToDelete) {
            await _cookieBox!.delete(key);
          }
        }
      }
    } catch (e) {
      throw CookieOperationException(
          'clear', 'Cookieの削除に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// オフライン時にキューに保存されたリクエストの一覧を取得します。
  ///
  /// 保存日時（`queuedAt`）の古い順に並びます。保存日時が同じ場合は、保存に
  /// 使ったキーを時刻として読み直した値で並べます。暗号化する前の保存領域から
  /// 移行を待っている項目も含み、その項目は [QueuedRequest.pendingMigration] が
  /// `true` になります。
  ///
  /// [QueuedRequest.headers] は、機密情報を含み得るヘッダの値を `***` に
  /// 置き換えます。対象は、名前を小文字にし `_` を `-` とみなしたときに
  /// `cookie`、`authorization`、`proxy-authorization` と一致するか、`auth`、
  /// `token`、`secret`、`session`、`csrf`、`xsrf`、`key`、`pass`、
  /// `credential`、`signature`、`jwt`、`cookie` のいずれかを含むものです。
  /// [ProxyConfig.idempotencyHeaderName] のヘッダは置き換えません。保存される
  /// ヘッダはクライアントが送ったものだけで、proxy が付けるヘッダは送信時に
  /// 加えます。URL のクエリは置き換えません。再送には保存した値をそのまま
  /// 使います。
  ///
  /// Returns: キューに保存されているリクエストの一覧。
  ///
  /// Throws:
  ///   * [QueueOperationException] キュー情報の取得に失敗した場合。
  Future<List<QueuedRequest>> getQueuedRequests() async {
    try {
      final entries =
          await _collectStoredEntries(ProxyStorageBox.queue, 'queuedAt');
      return entries
          .map((entry) => _mapToQueuedRequest(
                entry.data,
                pendingMigration: entry.pendingMigration,
              ))
          .toList();
    } catch (e) {
      throw QueueOperationException(
          'get', 'キューされたリクエストの取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// キューから除外されたリクエストの履歴を取得します。
  ///
  /// 記録した日時（`droppedAt`）の古い順に並びます。暗号化する前の保存領域から
  /// 移行を待っている履歴も含み、その履歴は [DroppedRequest.pendingMigration] が
  /// `true` になります。
  ///
  /// [limit] 取得する最大件数。並べた後の先頭からの件数です。
  ///
  /// Returns: ドロップされたリクエストの履歴。
  ///
  /// Throws:
  ///   * [QueueOperationException] 履歴情報の取得に失敗した場合。
  Future<List<DroppedRequest>> getDroppedRequests({int? limit}) async {
    try {
      if (limit != null && limit <= 0) {
        return const <DroppedRequest>[];
      }

      final entries = await _collectStoredEntries(
        ProxyStorageBox.droppedRequests,
        'droppedAt',
      );
      final selected = limit == null ? entries : entries.take(limit);
      return selected
          .map((entry) => _mapToDroppedRequest(
                entry.data,
                pendingMigration: entry.pendingMigration,
              ))
          .toList();
    } catch (e) {
      throw QueueOperationException('getDropped', 'ドロップされたリクエストの取得に失敗しました: $e',
          e is Exception ? e : null);
    }
  }

  /// ドロップされたリクエストの履歴を確認済みにします。
  ///
  /// 起動時に未確認の履歴を検知したあと、利用者へ提示し終えた時点で
  /// 呼び出してください。履歴自体は削除しないため、内容は後から参照できます。
  /// 暗号化する前の保存領域から移行を待っている履歴も確認済みにし、移行後に
  /// 未確認へ戻らないようにします。
  ///
  /// Returns: 確認済みへ変更した件数。
  ///
  /// Throws:
  ///   * [QueueOperationException] 更新に失敗した場合。履歴のロックを
  ///     30 秒以内に取得できなかった場合を含みます。
  Future<int> acknowledgeDroppedRequests() async {
    try {
      return await _droppedRequestLock.synchronized(() async {
        final excludedKeys =
            _excludedLegacyKeys(ProxyStorageBox.droppedRequests);
        final sources = [
          (box: _droppedRequestBox, isLegacy: false),
          (box: _legacyDroppedRequestBox, isLegacy: true),
        ];

        var updated = 0;
        for (final source in sources) {
          final box = source.box;
          if (box == null || !box.isOpen) {
            continue;
          }

          for (final key in box.keys.toList()) {
            if (!source.isLegacy && excludedKeys.contains(key.toString())) {
              continue;
            }

            final data = box.get(key) as Map?;
            if (data == null || data['acknowledged'] == true) {
              continue;
            }

            final updatedData = Map<String, dynamic>.from(data);
            updatedData['acknowledged'] = true;
            await box.put(key, updatedData);
            updated++;
          }
        }

        _unacknowledgedDroppedCount = null;
        return updated;
      }, timeout: _storageLockTimeout);
    } catch (e) {
      throw QueueOperationException('acknowledgeDropped',
          'ドロップされたリクエストの確認状態の更新に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// べき等性キーごとに、更新系リクエストがいまどうなっているかを返します。
  ///
  /// 画面が自分で決めたキー（`Idempotency-Key` など）で送った要求について、
  /// 送信待ち・隔離・届いた・ドロップのどれにあるかを返します。送信待ち・隔離・
  /// ドロップ履歴と、キューから送って上流が 2xx か 303 を返したキーの記録
  /// （[ProxyConfig.idempotencyRetention] の間）を探します。暗号化する前の
  /// 保存領域から移行を待っている分も探します。
  ///
  /// 同じキーが複数の場所にある場合は、[RequestState.delivered]、
  /// [RequestState.queued]、[RequestState.quarantined]、[RequestState.dropped]
  /// の順で先に当てはまるものを返します。どこにも無い場合は
  /// [RequestState.unknown] です。最初の転送で上流が 5xx 以外を返した要求と、
  /// [ProxyConfig.queueExcludePaths] に一致して送信待ちへ入れなかった要求は
  /// 記録しないため、[RequestState.unknown] になります（5xx の場合は送信待ちへ
  /// 入るため [RequestState.queued] です）。
  /// [ProxyConfig.enableIdempotencyKey] が `false` の場合は、すべて
  /// [RequestState.unknown] です。
  ///
  /// 照会するだけで、送信待ちや隔離の中身は変えません。
  ///
  /// [idempotencyKeys] 照会するべき等性キー。前後の空白を除いて照合し、
  ///   空のキーは無視します。同じキーを重ねて指定した場合も、そのまま返します。
  ///
  /// Returns: 指定した順（空のキーを除く）に並べた状態の一覧。
  ///
  /// Throws:
  ///   * [QueueOperationException] 保存領域が開いていない、または読めない場合。
  ///     どこにも無いのか分からないため、[RequestState.unknown] は返しません。
  Future<List<RequestStatus>> getRequestStatuses(
    List<String> idempotencyKeys,
  ) async {
    try {
      return _resolveRequestStatuses(idempotencyKeys);
    } catch (e) {
      throw QueueOperationException('getRequestStatuses',
          'リクエストの状態の照会に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// べき等性キーごとの状態を、保存領域から同期的に読み取ります。
  ///
  /// 送信待ちから隔離・ドロップ履歴・届いた記録へ移すときは、移し先へ書いて
  /// から元を消すため、途中では両方にあります。途中で処理を譲ると、読み終えた
  /// 場所から未読の場所へ移った要求を見落として [RequestState.unknown] を返す
  /// ため、すべての保存領域を `await` を挟まずに読みます。
  ///
  /// [idempotencyKeys] 照会するべき等性キー。
  ///
  /// Returns: 指定した順（空のキーを除く）に並べた状態の一覧。
  ///
  /// Throws:
  ///   * [StateError] 保存領域が開いていない場合。
  List<RequestStatus> _resolveRequestStatuses(List<String> idempotencyKeys) {
    final keys = [
      for (final key in idempotencyKeys)
        if (key.trim().isNotEmpty) key.trim(),
    ];
    if (keys.isEmpty) {
      return const <RequestStatus>[];
    }

    if (!(_config?.enableIdempotencyKey ?? true)) {
      return [
        for (final key in keys)
          RequestStatus(idempotencyKey: key, state: RequestState.unknown),
      ];
    }

    final queueBox = _queueBox;
    final quarantineBox = _quarantinedRequestBox;
    final droppedBox = _droppedRequestBox;
    final idempotencyBox = _idempotencyBox;
    if (queueBox == null ||
        !queueBox.isOpen ||
        quarantineBox == null ||
        !quarantineBox.isOpen ||
        droppedBox == null ||
        !droppedBox.isOpen ||
        idempotencyBox == null ||
        !idempotencyBox.isOpen) {
      throw StateError('storage is not open');
    }

    final wanted = keys.toSet();

    // 保存領域ごとに、照会されたキーの最初の記録を控える。旧平文 Box と同じ
    // キーの記録は、移行の巻き戻しに失敗した古い写しのため、暗号化 Box の側を
    // 読まない（一覧や件数と同じ扱い）
    Map<String, Map> findRecords(ProxyStorageBox kind, Box encryptedBox) {
      final excludedKeys = _excludedLegacyKeys(kind);
      final found = <String, Map>{};
      for (final (box, isLegacy) in [
        (encryptedBox, false),
        (_legacyBoxFor(kind), true),
      ]) {
        if (box == null || !box.isOpen) {
          continue;
        }
        for (final storageKey in box.keys) {
          if (!isLegacy && excludedKeys.contains(storageKey.toString())) {
            continue;
          }
          final data = box.get(storageKey);
          if (data is! Map) {
            continue;
          }
          final key = data['idempotencyKey'];
          if (key is String && wanted.contains(key)) {
            found.putIfAbsent(key, () => data);
          }
        }
      }
      return found;
    }

    final queued = findRecords(ProxyStorageBox.queue, queueBox);
    final quarantined = findRecords(ProxyStorageBox.quarantine, quarantineBox);
    final dropped = findRecords(ProxyStorageBox.droppedRequests, droppedBox);

    DateTime? parseAcceptedAt(String? value) =>
        DateTime.tryParse(value ?? '')?.toUtc();

    return [
      for (final key in keys)
        if (_isIdempotencyKeyCompleted(key))
          RequestStatus(idempotencyKey: key, state: RequestState.delivered)
        else if (queued[key] case final data?)
          RequestStatus(
            idempotencyKey: key,
            state: RequestState.queued,
            acceptedAt: parseAcceptedAt(_resolveQueuedAcceptedAt(data)),
          )
        else if (quarantined[key] case final data?)
          RequestStatus(
            idempotencyKey: key,
            state: RequestState.quarantined,
            acceptedAt: parseAcceptedAt(_resolveQueuedAcceptedAt(data)),
            statusCode: data['statusCode'] as int? ?? 0,
          )
        else if (dropped[key] case final data?)
          RequestStatus(
            idempotencyKey: key,
            state: RequestState.dropped,
            acceptedAt: parseAcceptedAt(data['acceptedAt'] as String?),
            statusCode: data['statusCode'] as int? ?? 0,
          )
        else
          RequestStatus(idempotencyKey: key, state: RequestState.unknown),
    ];
  }

  /// 隔離されたリクエストの一覧を取得します。
  ///
  /// 上流に拒否されて再送を中止したリクエストのうち、
  /// [ProxyConfig.dropPolicy] が [DropPolicy.quarantine] の場合に退避した
  /// ものを返します。本文は返しません。
  ///
  /// [limit] 取得する最大件数。
  ///
  /// Returns: 隔離されているリクエストの一覧。隔離した日時（`quarantinedAt`）の
  ///   古い順に並び、[limit] は並べた後の先頭からの件数です。暗号化する前の
  ///   保存領域から移行を待っている項目も含み、その項目は
  ///   [QuarantinedRequest.pendingMigration] が `true` になります。
  ///
  /// Throws:
  ///   * [QueueOperationException] 取得に失敗した場合。
  Future<List<QuarantinedRequest>> getQuarantinedRequests({int? limit}) async {
    try {
      if (limit != null && limit <= 0) {
        return const <QuarantinedRequest>[];
      }

      final entries = await _collectStoredEntries(
        ProxyStorageBox.quarantine,
        'quarantinedAt',
      );
      final selected = limit == null ? entries : entries.take(limit);
      return selected
          .map((entry) => _mapToQuarantinedRequest(
                entry.key,
                entry.data,
                pendingMigration: entry.pendingMigration,
              ))
          .toList();
    } catch (e) {
      throw QueueOperationException('getQuarantined',
          '隔離されたリクエストの取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 隔離されたリクエストをキューへ戻して再送します。
  ///
  /// 拒否の原因を解消したあとに呼び出してください。再試行回数は初期化し、
  /// オンラインであれば直ちに送信を試みます。
  ///
  /// [id] [getQuarantinedRequests] が返した識別子。
  ///
  /// Returns: キューへ戻した場合は `true`。該当が無い場合と、暗号化する前の
  ///   保存領域から移行を待っている項目の場合は `false`。
  ///
  /// Throws:
  ///   * [QueueOperationException] 操作に失敗した場合。隔離のロックを
  ///     30 秒以内に取得できなかった場合を含みます。
  Future<bool> retryQuarantinedRequest(String id) async {
    return await _retryQuarantinedRequestInternal(id) ==
        _QuarantineOperationResult.done;
  }

  /// 認証待ちで一時停止したキューの送信を再開します。
  ///
  /// [ProxyConfig.authRequiredStatusCodes] の応答で一時停止したキューを、
  /// 利用者がログインし直した後に再開します。一時停止の原因になった要求から
  /// 順に送ります。別の処理がキューを扱っている間は、その後の定期処理
  /// （5 秒ごと）で送ります。同じ要求がまた同じ応答を返した場合は、再び
  /// 一時停止します。
  ///
  /// [ProxyConfig.queueOwnerResolver] が例外を投げて一時停止したキュー
  /// （[QueuePauseReason.ownerUnresolved]）も再開します。その場合、持ち主が
  /// 分かっている要求は、ログインしたのが別の持ち主とみなされるため、
  /// 送らずに `owner_changed` としてキューから取り除かれます。
  ///
  /// 一時停止していない場合も呼び出せます。その場合、呼び出す前から送信中の
  /// 要求が認証が必要との応答を返しても、古いセッションで送った要求として
  /// 一時停止しません。停止中は何もしません。429 による送信の控え
  /// （[QueuePauseReason.rateLimited]）は解除しません。控えは
  /// [ProxyStats.queuePausedUntil] に自動で解けます。
  Future<void> resumeQueue() async {
    if (!_isRunning) {
      return;
    }
    _resumeQueueAfterAuthentication();
  }

  /// キューを一時停止させた要求をキューから取り除き、送信を再開します。
  ///
  /// ログインし直しても同じ応答が返る要求（権限の不足や、古いセッションの
  /// CSRF トークンを含む要求など）で、キューが止まり続けないようにします。
  /// 取り除いた要求は、4xx で拒否された要求と同じく [ProxyConfig.dropPolicy]
  /// に従って隔離またはドロップ履歴へ移し、理由は `authentication_required`
  /// です。ただし隔離する方針で、1 件で [ProxyConfig.quarantineMaxBytes] を
  /// 超える要求は、4xx の場合と同じく本文を持たないドロップ履歴へ
  /// `quarantine_too_large` として記録します。429 による送信の控え
  /// （[QueuePauseReason.rateLimited]）と、持ち主を判定できなかったことによる
  /// 一時停止（[QueuePauseReason.ownerUnresolved]）は対象外で、`false` を
  /// 返します。
  ///
  /// Returns: 取り除いた場合は `true`。一時停止していない場合、停止中の場合、
  ///   要求が既にキューに無い場合は `false` です。最後の場合も一時停止は
  ///   解除して送信を再開します。
  ///
  /// Throws:
  ///   * [QueueOperationException] 隔離またはドロップ履歴へ記録できなかった
  ///     場合と、キュー・隔離・ドロップ履歴のいずれかのロックを 30 秒以内に
  ///     取得できなかった場合。要求はキューに残り、一時停止も続きます。
  Future<bool> skipPausedRequest() async {
    if (!_isRunning || _queuePauseReason == null) {
      return false;
    }

    final bool removed;
    try {
      removed = await _queueDrainLock.synchronized(() async {
        final key = _pausedQueueKey;
        final box = _queueBox;
        if (_queuePauseReason == null ||
            key == null ||
            box == null ||
            !box.isOpen ||
            _isClosingStorage) {
          return false;
        }

        final data = box.get(key) as Map?;
        if (data == null) {
          _clearQueuePause();
          return false;
        }

        // 保存が終わるまで stop() が Box を閉じないよう、保存中であることを示す
        final saving = Completer<void>();
        _queuedItemSaving = saving.future;
        try {
          final statusCode = _pausedStatusCode ?? 0;
          final removal = await _removeRejectedQueuedItem(
            box,
            key,
            data,
            statusCode: statusCode,
            reason: _authenticationRequiredDropReason,
            errorMessage: 'HTTP $statusCode',
          );
          if (!removal.removed) {
            throw QueueOperationException(
              'skipPaused',
              '一時停止させた要求を隔離またはドロップ履歴へ記録できませんでした',
              null,
            );
          }

          _clearQueuePause();
          final event = removal.event;
          if (event != null) {
            _emitEvent(event.type, data['url'] as String? ?? '', event.data);
          }
          return true;
        } finally {
          saving.complete();
          if (identical(_queuedItemSaving, saving.future)) {
            _queuedItemSaving = null;
          }
        }
      }, timeout: _storageLockTimeout);
    } on QueueOperationException {
      rethrow;
    } catch (e) {
      throw QueueOperationException(
          'skipPaused', '一時停止させた要求を取り除けませんでした: $e', e is Exception ? e : null);
    }

    if (_queuePauseReason == null) {
      // ignore: discarded_futures
      _drainQueue();
    }
    return removed;
  }

  /// 隔離されたリクエストをキューへ戻し、操作の結果を返します。
  ///
  /// 隔離のロックの中でキューへ戻し、ロックを離してからキュー消化を始めます
  /// （ロックの順序を守り、互いに待ち合って止まらないようにするため）。
  ///
  /// [id] 隔離領域内での識別子。
  ///
  /// Returns: 操作の結果。
  ///
  /// Throws:
  ///   * [QueueOperationException] 操作に失敗した場合。
  Future<_QuarantineOperationResult> _retryQuarantinedRequestInternal(
    String id,
  ) async {
    try {
      final result = await _quarantineLock.synchronized(() async {
        if (_isPendingLegacyQuarantine(id)) {
          return _QuarantineOperationResult.pendingMigration;
        }

        final quarantineBox = _quarantinedRequestBox;
        final queueBox = _queueBox;
        if (quarantineBox == null ||
            !quarantineBox.isOpen ||
            queueBox == null ||
            !queueBox.isOpen) {
          return _QuarantineOperationResult.notFound;
        }

        final data = quarantineBox.get(id) as Map?;
        if (data == null) {
          return _QuarantineOperationResult.notFound;
        }

        final now = DateTime.now();
        final queueData = Map<String, dynamic>.from(data)
          ..remove('quarantinedAt')
          ..remove('reason')
          ..remove('errorMessage')
          ..remove('statusCode')
          ..remove('responseBodyPreview')
          ..['retryCount'] = 0
          ..['nextRetryAt'] = now.toIso8601String()
          // 再送は改めて受け付けた時点を起点にし、待機中の要求より後に送る。
          // 業務上の発生時刻は acceptedAt が保持するため、ここでは触れない。
          ..['queuedAt'] = now.toIso8601String();

        final key = _generateUniqueStorageKey(queueBox, _legacyQueueBox);
        await queueBox.put(key, queueData);
        await quarantineBox.delete(id);

        _emitEvent(ProxyEventType.requestQueued,
            queueData['url'] as String? ?? '', {'queueId': key});
        return _QuarantineOperationResult.done;
      }, timeout: _storageLockTimeout);

      if (result == _QuarantineOperationResult.done) {
        // ignore: discarded_futures
        _drainQueue();
      }
      return result;
    } catch (e) {
      throw QueueOperationException('retryQuarantined',
          '隔離されたリクエストの再送に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 隔離の記録が、移行を待っている旧平文 Box の記録かどうかを返します。
  ///
  /// [id] 隔離領域内での識別子。
  ///
  /// Returns: 移行を待っている記録の場合は `true`。
  bool _isPendingLegacyQuarantine(String id) {
    final legacyBox = _legacyQuarantineBox;
    if (legacyBox != null && legacyBox.isOpen && legacyBox.containsKey(id)) {
      return true;
    }
    return _excludedLegacyKeys(ProxyStorageBox.quarantine).contains(id);
  }

  /// 隔離されたリクエストを破棄します。
  ///
  /// 内容を確認したうえで送信しないと判断した場合に呼び出してください。
  ///
  /// [id] [getQuarantinedRequests] が返した識別子。
  ///
  /// Returns: 破棄した場合は `true`。該当が無い場合と、暗号化する前の保存領域から
  ///   移行を待っている項目の場合は `false`。
  ///
  /// Throws:
  ///   * [QueueOperationException] 操作に失敗した場合。隔離のロックを
  ///     30 秒以内に取得できなかった場合を含みます。
  Future<bool> discardQuarantinedRequest(String id) async {
    return await _discardQuarantinedRequestInternal(id) ==
        _QuarantineOperationResult.done;
  }

  /// 隔離されたリクエストを破棄し、操作の結果を返します。
  ///
  /// [id] 隔離領域内での識別子。
  ///
  /// Returns: 操作の結果。
  ///
  /// Throws:
  ///   * [QueueOperationException] 操作に失敗した場合。
  Future<_QuarantineOperationResult> _discardQuarantinedRequestInternal(
    String id,
  ) async {
    try {
      return await _quarantineLock.synchronized(() async {
        if (_isPendingLegacyQuarantine(id)) {
          return _QuarantineOperationResult.pendingMigration;
        }

        final box = _quarantinedRequestBox;
        if (box == null || !box.isOpen || !box.containsKey(id)) {
          return _QuarantineOperationResult.notFound;
        }

        await box.delete(id);
        return _QuarantineOperationResult.done;
      }, timeout: _storageLockTimeout);
    } catch (e) {
      throw QueueOperationException('discardQuarantined',
          '隔離されたリクエストの破棄に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 隔離されたリクエストを全て破棄します。
  ///
  /// 暗号化する前の保存領域から移行を待っている項目も破棄します。
  ///
  /// Throws:
  ///   * [QueueOperationException] 破棄に失敗した場合。隔離のロックを
  ///     30 秒以内に取得できなかった場合を含みます。
  Future<void> clearQuarantinedRequests() async {
    try {
      await _quarantineLock.synchronized(() async {
        await _quarantinedRequestBox?.clear();
        // 利用者の意図は全件の破棄のため、移行を待っている分も消す。
        // 移行と同じロックの中で消し、書き写しで暗号化 Box に残らないようにする。
        await _clearLegacyBox(ProxyStorageBox.quarantine);
      }, timeout: _storageLockTimeout);
    } catch (e) {
      throw QueueOperationException('clearQuarantined',
          '隔離されたリクエストの破棄に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// ドロップされたリクエストの履歴を全て削除します。
  ///
  /// 暗号化する前の保存領域から移行を待っている履歴も削除します。
  ///
  /// Throws:
  ///   * [QueueOperationException] 履歴の削除に失敗した場合。履歴のロックを
  ///     30 秒以内に取得できなかった場合を含みます。
  Future<void> clearDroppedRequests() async {
    try {
      await _droppedRequestLock.synchronized(() async {
        await _droppedRequestBox?.clear();
        // 利用者の意図は全件の削除のため、移行を待っている分も消す。
        // 移行と同じロックの中で消し、書き写しで暗号化 Box に残らないようにする。
        await _clearLegacyBox(ProxyStorageBox.droppedRequests);
        _unacknowledgedDroppedCount = null;
      }, timeout: _storageLockTimeout);
    } catch (e) {
      throw QueueOperationException('clearDropped',
          'ドロップされたリクエスト履歴の削除に失敗しました: $e', e is Exception ? e : null);
    }
  }

  /// 保存している WebStorage の写しを削除します。
  ///
  /// [ProxyConfig.enableWebStorageInheritance] で受け渡した写し（画面の
  /// localStorage など）を、利用者のサインアウトや端末の引き渡しの前に
  /// 消すために使います。稼働中かどうかと設定によらず呼び出せます。
  ///
  /// * 写しの暗号化 Box を開いている場合（有効な設定で稼働中）は、記録を
  ///   消して Box を圧縮します。
  /// * 開いていない場合は、暗号化 Box（`proxy_web_storage_secure`）と
  ///   0.25.0 までの平文の Box（`proxy_web_storage`）をファイルごと削除します。
  ///   この isolate の別のインスタンスが開いている Box は、閉じずに記録を
  ///   消して圧縮します。
  ///
  /// ファイルを消す・圧縮するだけで、フラッシュ上の物理的な消去は保証
  /// しません。暗号化の鍵や他の保存領域には触れません。
  ///
  /// Throws:
  ///   * [CacheOperationException] 削除に失敗した場合（`operation` は
  ///     `clearWebStorageSnapshot`）。
  Future<void> clearWebStorageSnapshot() async {
    try {
      // 段階 2 が Box を開く処理や復旧 API と重ならないよう、初期化と同じ
      // 直列化に入る
      await _storageInitializationLock.synchronized(() async {
        final directoryPath = await _resolveStorageDirectoryForMaintenance();
        // 開いている Box（稼働中のこのインスタンスのものを含む）は閉じずに
        // 空にして圧縮し、開いていない Box はファイルごと削除する
        for (final name in [
          _encryptedWebStorageBoxName,
          _legacyWebStorageBoxName,
        ]) {
          await _clearOrDeleteBox(name, directoryPath);
        }
      });
    } catch (e) {
      throw CacheOperationException(
        'clearWebStorageSnapshot',
        'WebStorage の写しの削除に失敗しました: $e',
        e is Exception ? e : null,
      );
    }
  }

  /// 起動していなくても、Hive の保存先ディレクトリを求めます。
  ///
  /// 段階 1 を済ませていればその値を使い、済ませていなければ Hive を
  /// 初期化してポート設定 Box を開き、そのファイルの場所から求めます
  /// （復旧 API と同じ）。初期化のロックを保持したまま呼びます。
  ///
  /// Returns: 保存先ディレクトリのパス。
  ///
  /// Throws:
  ///   * [StateError] Box のファイルの場所を取得できない場合。
  Future<String> _resolveStorageDirectoryForMaintenance() async {
    final knownPath = _hiveDirectoryPath;
    if (knownPath != null) {
      return knownPath;
    }

    if (!Hive.isAdapterRegistered(0)) {
      await Hive.initFlutter();
    }
    final portPreferenceBox = await Hive.openBox(_portPreferenceBoxName);
    return _resolveHiveDirectoryPath(portPreferenceBox);
  }

  /// 暗号化した保存領域を、利用者の確認を経て復旧します。
  ///
  /// `start()` や Cookie API が [StorageIntegrityException] で失敗し、再試行しても
  /// 解消しない場合に、失われる内容を利用者へ説明し、同意を得てから呼び出して
  /// ください。この isolate の proxy のいずれかが稼働中または起動処理中の場合は、
  /// 使用中の Box を閉じないよう何もしません
  /// （[StorageRecoveryRejection.proxyActive]）。
  ///
  /// 直前に `start()` と同じく鍵を読み直し、同じ時間の上限で暗号化 Box と照合して、
  /// 次のとおり扱います。
  /// * 鍵を一時的に読めない場合は、何もしません
  ///   （[StorageRecoveryRejection.temporarilyUnavailable]）。
  /// * 鍵があり、キュー・隔離・ドロップ履歴の Box に問題が無い場合は、何もしません
  ///   （[StorageRecoveryRejection.startWillSucceed]）。Cookie Box だけの問題は
  ///   `start()` が Cookie Box を破棄して続けるためです。
  /// * 鍵があり、問題のある Box がある場合は、鍵を残して Box ごとに扱います。
  ///   鍵と一致しない Box は削除します。先頭側が壊れた Box は、鍵と一致する
  ///   最初の記録から後ろを残して作り直します（失われる先頭側の記録の件数は
  ///   分かりません）。照合が時間の上限を超えた Box と先頭側が壊れた Box は、
  ///   Box を閉じた後に Box ごとに 2 分を上限として照合し直し、その結果で
  ///   扱います（鍵と一致しなければ削除、先頭側が壊れていれば作り直し）。
  ///   先頭の記録が書きかけで鍵と一致する記録も無ければ、0 バイトに切り詰めます
  ///   （開いたときに Hive も同じく切り詰めるため、失うものはありません）。
  ///   問題の無い Box は残します。照合し直しがどれかの Box で 2 分を超えた
  ///   場合は、何も削除・作り直しせずに返します
  ///   （[StorageRecoveryRejection.verificationTimedOut]）。
  /// * 鍵の形式が正しくない場合、または鍵なし・読み取り不能の場合（中身のある
  ///   暗号化 Box があれば、読み直しても続く場合）は、次のとおりです。
  ///   キュー・隔離・ドロップ履歴の Box のどれかに中身があれば、暗号化 Box
  ///   （Cookie・キュー・隔離・ドロップ履歴）をすべて削除してから鍵を削除します。
  ///   結果の一覧には含めませんが、同じ鍵で暗号化した応答キャッシュと
  ///   WebStorage の写しも削除します。Cookie も消えるため、再ログインが
  ///   必要になります。どれにも中身が無ければ
  ///   何も消しません（[StorageRecoveryRejection.startWillSucceed]）。
  ///
  /// 鍵を書き込めずに起動に失敗した場合（[StorageIntegrityFailure.keyWriteFailed]）は、
  /// 消す必要のある Box が無いため何もしません
  /// （[StorageRecoveryRejection.startWillSucceed]）。時間をおいて `start()` を
  /// 再試行してください。
  ///
  /// 削除や作り直しの前に proxy の Box をすべて閉じます。作り直しは置き換えが
  /// 終わるまで元のファイルを残すため、途中で失敗しても再実行できます。
  /// 暗号化する前の旧平文 Box は削除しません（鍵が無くても読めるため、次の
  /// `start()` で移行します）。終了後は、プロセスを再起動せずに `start()` を
  /// 呼び出せます。鍵を削除した場合、次の `start()` は新しい鍵を生成します。
  ///
  /// 暗号化された記録の件数は読めないため返しません。起動に失敗した後の
  /// [getStats] は 0 件を返すため、確認画面の根拠には使わないでください。
  ///
  /// Returns: 実行したかどうか、削除・作り直し・そのまま残した Box、鍵を
  ///   削除したかどうか。
  ///
  /// Throws:
  ///   * [StorageRecoveryException] Box のファイルや鍵の削除などに失敗した場合。
  Future<EncryptedStorageRecoveryResult> recoverEncryptedStorage() async {
    if (_activeInstances.isNotEmpty) {
      return const EncryptedStorageRecoveryResult.rejected(
        StorageRecoveryRejection.proxyActive,
      );
    }

    try {
      // 初期化と同じ直列化に入り、Cookie API がきっかけの初期化とも重ならないようにする
      return await _storageInitializationLock.synchronized(_runStorageRecovery);
    } on StorageRecoveryException {
      rethrow;
    } catch (error) {
      throw StorageRecoveryException(
        'Failed to recover encrypted storage: $error',
        error,
      );
    }
  }

  /// プロキシサーバの統計情報を取得します。
  ///
  /// キュー・隔離・ドロップ履歴の件数には、暗号化する前の保存領域から移行を
  /// 待っている分も含みます。保存領域を開く前に起動に失敗した場合
  /// （[StorageIntegrityException] など）と停止後は、これらの件数は 0 です。
  ///
  /// Returns: リクエスト数、キャッシュヒット率、キュー長などの統計情報。
  ///
  /// Throws:
  ///   * [StatsOperationException] 統計情報の取得に失敗した場合。
  Future<ProxyStats> getStats() async {
    try {
      // 暗号化する前の保存領域から移行を待っている分も含める。
      // 未送信があるときに精算させない、といった判断で見落とさないようにするため。
      final queueLength = _countStoredEntries(ProxyStorageBox.queue);
      final droppedRequestsCount =
          _countStoredEntries(ProxyStorageBox.droppedRequests);
      final quarantinedCount = _countStoredEntries(ProxyStorageBox.quarantine);
      final unacknowledgedDroppedCount = _countUnacknowledgedDroppedRequests();
      final uptime = _startedAt != null
          ? DateTime.now().difference(_startedAt!)
          : Duration.zero;
      final queuePause = _currentQueuePause();

      return ProxyStats(
        totalRequests: _totalRequests,
        cacheHits: _cacheHits,
        cacheMisses: _cacheMisses,
        cacheHitRate: _totalRequests > 0 ? _cacheHits / _totalRequests : 0.0,
        queueLength: queueLength,
        droppedRequestsCount: droppedRequestsCount,
        unacknowledgedDroppedCount: unacknowledgedDroppedCount,
        quarantinedCount: quarantinedCount,
        queuePausedReason: queuePause.reason,
        queuePausedUntil: queuePause.until,
        startedAt: _startedAt ?? DateTime.now(),
        uptime: uptime,
      );
    } catch (e) {
      throw StatsOperationException(
          '統計情報の取得に失敗しました: $e', e is Exception ? e : null);
    }
  }

  // ──────────────────────────────────────────────────────
  // プライベートメソッド
  // ──────────────────────────────────────────────────────

  /// 未確認のドロップ履歴の件数を数えます。
  ///
  /// Returns: `acknowledged` が `false` の履歴件数。
  int _countUnacknowledgedDroppedRequests() {
    final cached = _unacknowledgedDroppedCount;
    if (cached != null) {
      return cached;
    }

    final excludedKeys = _excludedLegacyKeys(ProxyStorageBox.droppedRequests);
    final sources = [
      (box: _droppedRequestBox, isLegacy: false),
      (box: _legacyDroppedRequestBox, isLegacy: true),
    ];

    var count = 0;
    for (final source in sources) {
      final box = source.box;
      if (box == null || !box.isOpen) {
        continue;
      }

      for (final key in box.keys) {
        if (!source.isLegacy && excludedKeys.contains(key.toString())) {
          continue;
        }
        final data = box.get(key) as Map?;
        if (data != null && data['acknowledged'] != true) {
          count++;
        }
      }
    }

    _unacknowledgedDroppedCount = count;
    return count;
  }

  /// デフォルト設定を読み込みます。
  ///
  /// [start] で設定を省略した場合に使う、ビルトインの既定の設定を返します。
  /// 設定ファイルは読み込みません。`origin` が空のため、上流へは転送しません。
  ///
  /// Returns: プロキシサーバの設定オブジェクト。
  Future<ProxyConfig> _loadDefaultConfig() async {
    // 設定ファイルは読み込まず、ビルトインの既定値を使う
    return ProxyConfig(
      origin: '',
      host: '127.0.0.1',
      port: 0,
      preferredPort: 0,
      cacheMaxSize: 200 * 1024 * 1024, // 200MB
      cacheTtl: {
        'text/html': 3600,
        'text/css': 86400,
        'application/javascript': 86400,
        'image/*': 604800,
        'default': 86400,
      },
      cacheStale: {
        'text/html': 86400,
        'text/css': 604800,
        'image/*': 2592000,
        'default': 259200,
      },
      connectTimeout: const Duration(seconds: 5),
      requestTimeout: const Duration(seconds: 20),
      retryBackoffSeconds: [1, 2, 5, 10, 20, 30],
      enableAdminApi: false,
      logLevel: 'info',
    );
  }

  /// Hiveデータベースの初期化を行います。
  ///
  /// 段階 1（鍵と Cookie Box）と段階 2（キュー、べき等性キーなどの Box）を
  /// 順に完了させます。応答キャッシュは含みません（[_openCacheInBackground]）。
  Future<void> _initializeStorage() async {
    await _ensureDataStage();
  }

  /// 保存領域の初期化の段階 2 を実行します。
  ///
  /// `start()` だけが呼び出します。段階 1 の完了を待ってから、段階 1 と
  /// 同じ直列化の中で実行します。実行中の段階 2 があればその結果を共有します。
  /// 完了済みの結果を使う場合も初期化のロックを 1 回通り、Box が閉じられて
  /// いないことと保存領域の世代が変わっていないことを確かめ直します。失敗した
  /// 場合は段階 2 の結果だけを捨て、段階 1 の結果（Cookie Box）はそのまま
  /// 使えるようにします。
  Future<void> _ensureDataStage() async {
    await _ensureKeyStage();

    final current = _dataStageFuture;
    if (current != null && !_dataStageCompleted) {
      // 実行中の段階 2 を共有する
      (await current).unwrap();
      return;
    }

    // 完了済みの結果を使う場合も、初期化のロックを 1 回通ってから確かめ直す。
    // 照合の間に復旧 API がこのロックの中で Box を削除・作り直していた場合に、
    // 閉じた Box や古い鍵のまま起動しないため
    final wasCompleted = current != null;
    late final Future<_StageOutcome<void>> stage;
    stage = _storageInitializationLock.synchronized(() async {
      try {
        if (!wasCompleted || !_isDataStageFresh) {
          await _runDataStage();
        }
        if (identical(_dataStageFuture, stage)) {
          _dataStageCompleted = true;
        }
        return const _StageOutcome<void>.success(null);
      } catch (error, stackTrace) {
        if (identical(_dataStageFuture, stage)) {
          _dataStageFuture = null;
        }
        return _StageOutcome<void>.failure(error, stackTrace);
      }
    });
    _dataStageFuture = stage;
    _dataStageCompleted = false;
    (await stage).unwrap();
  }

  /// 完了済みの段階 2 の結果を、そのまま使えるかどうかを返します。
  ///
  /// 段階 2 で開いた Box がどれも閉じられておらず、段階 1 を済ませた後に
  /// 保存領域の世代が変わっていない場合に `true` です。
  bool get _isDataStageFresh =>
      _keyStageGeneration == _storageGeneration &&
      _dataStageBoxes.every((box) => box != null && box.isOpen);

  /// 段階 2 で開く Box の一覧を返します（移行を待つ旧平文 Box と、応答
  /// キャッシュの組は含みません）。
  ///
  /// 段階 2 の結果をそのまま使えるか（どれも閉じられていないか）の判定に使います。
  /// WebStorage の Box は、[ProxyConfig.enableWebStorageInheritance] が
  /// `true` の場合だけ開くため、その場合だけ含めます。
  List<Box?> get _dataStageBoxes => [
        if (_isWebStorageInheritanceEnabled) _webStorageBox,
        _idempotencyBox,
        _queueBox,
        _quarantinedRequestBox,
        _droppedRequestBox,
      ];

  /// 段階 2 の本体です。
  ///
  /// WebStorage、べき等性キーの Box と、段階 1 で確定した鍵で
  /// キュー・隔離・ドロップ履歴の暗号化 Box を開き、旧平文 Box を移行します。
  /// WebStorage の Box の扱いは [_openWebStorageBox] を参照してください。
  /// このインスタンスで鍵を生成した場合は、旧平文 Box を開いてキーの一覧を
  /// 持つだけにし、移行は待ち時間の後へ遅らせます。
  ///
  /// 失敗した場合は、この呼び出しで開いた Box を閉じ、フィールドを `null` に
  /// 戻してから例外を送出します。
  ///
  /// 初期化のロックを保持したまま実行されます。ロックは再入できないため、
  /// ここから `_ensure` で始まる関数や Cookie を保存する関数を呼んではいけません。
  /// 段階 1 の後に復旧 API が保存領域を変えていた場合（別のインスタンスの復旧を
  /// 含む）は、古い鍵を使わないよう、ロックの中で段階 1 の本体をやり直してから
  /// 進みます。
  ///
  /// Throws:
  ///   * [StorageIntegrityException] やり直した段階 1 が判定表で起動失敗と
  ///     なった場合。
  ///   * [StateError] 段階 1 で鍵と保存先が確定していない場合。
  Future<void> _runDataStage() async {
    if (_storageEncryptionKey == null ||
        _hiveDirectoryPath == null ||
        _keyStageGeneration != _storageGeneration) {
      await _runKeyStage();
    }

    final encryptionKey = _storageEncryptionKey;
    final directoryPath = _hiveDirectoryPath;
    if (encryptionKey == null || directoryPath == null) {
      throw StateError('Encrypted storage is not initialized');
    }

    final openedBoxes = <BoxBase>[];
    try {
      // 応答キャッシュは段階 2 では開かない（[_openCacheInBackground]）
      _webStorageBox = await _openWebStorageBox(
        directoryPath,
        encryptionKey,
        openedBoxes,
      );
      _idempotencyBox = await _openIdempotencyBox(directoryPath, openedBoxes);
      _queueBox = await _openBoxTracked(
        _encryptedQueueBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
      _quarantinedRequestBox = await _openBoxTracked(
        _encryptedQuarantineBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
      _droppedRequestBox = await _openBoxTracked(
        _encryptedDroppedRequestBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
      _unacknowledgedDroppedCount = null;

      await _prepareLegacyMigration(directoryPath, openedBoxes);

      // キューの件数と大きさを開いた時点で数えておき、投入のたびに全件を
      // 数え直さないようにする。上限を超えていても既存の要求は消さない
      _measureQueueUsage(_queueBox!);
    } catch (_) {
      await _closeBoxesQuietly(openedBoxes);
      _webStorageBox = null;
      _idempotencyBox = null;
      _queueBox = null;
      _quarantinedRequestBox = null;
      _droppedRequestBox = null;
      _legacyQueueBox = null;
      _legacyQuarantineBox = null;
      _legacyDroppedRequestBox = null;
      _pendingLegacyKeys.clear();
      rethrow;
    }
  }

  /// 失敗時の後始末として Box を閉じます。
  ///
  /// 元の失敗を呼び出し側へ伝えるため、閉じる処理の失敗は送出しません。
  ///
  /// [boxes] 閉じる Box の一覧。
  Future<void> _closeBoxesQuietly(Iterable<BoxBase> boxes) async {
    for (final box in boxes) {
      if (!box.isOpen) {
        continue;
      }
      try {
        await box.close();
      } catch (_) {
        // 元の失敗を優先して送出するため、閉じる処理の失敗は無視する
      }
    }
  }

  /// キュー消化・隔離・ドロップ履歴の排他を取得するまでの上限時間を返します。
  Duration get _storageLockTimeout =>
      _storageTestHooks?.storageLockTimeout ?? _defaultStorageLockTimeout;

  /// 移行を待っている旧平文 Box があるかどうかを返します。
  bool get _hasPendingLegacyMigration =>
      _legacyQueueBox != null ||
      _legacyQuarantineBox != null ||
      _legacyDroppedRequestBox != null;

  /// 種類に対応する暗号化 Box を返します。
  ///
  /// [kind] Box の種類。
  ///
  /// Returns: 暗号化 Box。開いていない場合は `null`。
  Box? _encryptedBoxFor(ProxyStorageBox kind) {
    return switch (kind) {
      ProxyStorageBox.queue => _queueBox,
      ProxyStorageBox.quarantine => _quarantinedRequestBox,
      ProxyStorageBox.droppedRequests => _droppedRequestBox,
      ProxyStorageBox.cookies => _cookieBox,
    };
  }

  /// 種類に対応する、移行を待っている旧平文 Box を返します。
  ///
  /// [kind] Box の種類。
  ///
  /// Returns: 旧平文 Box。移行を待っていない場合は `null`。
  Box? _legacyBoxFor(ProxyStorageBox kind) {
    return switch (kind) {
      ProxyStorageBox.queue => _legacyQueueBox,
      ProxyStorageBox.quarantine => _legacyQuarantineBox,
      ProxyStorageBox.droppedRequests => _legacyDroppedRequestBox,
      ProxyStorageBox.cookies => null,
    };
  }

  /// 種類に対応する、移行を待っている旧平文 Box を設定します。
  ///
  /// [kind] Box の種類。
  /// [box] 設定する旧平文 Box。移行を終えた場合は `null`。
  void _setLegacyBox(ProxyStorageBox kind, Box? box) {
    switch (kind) {
      case ProxyStorageBox.queue:
        _legacyQueueBox = box;
      case ProxyStorageBox.quarantine:
        _legacyQuarantineBox = box;
      case ProxyStorageBox.droppedRequests:
        _legacyDroppedRequestBox = box;
      case ProxyStorageBox.cookies:
        break;
    }
  }

  /// 暗号化 Box の側で対象から外す、移行を待っているキーの一覧を返します。
  ///
  /// 旧平文 Box が開いていて空でない間だけ外します。旧 Box が空になった後は、
  /// 書き写した記録が唯一の記録になるためです。
  ///
  /// [kind] Box の種類。
  ///
  /// Returns: 外すキーの一覧。外すものが無い場合は空の集合。
  Set<String> _excludedLegacyKeys(ProxyStorageBox kind) {
    final legacyBox = _legacyBoxFor(kind);
    if (legacyBox == null || !legacyBox.isOpen || legacyBox.isEmpty) {
      return const <String>{};
    }
    return _pendingLegacyKeys[kind] ?? const <String>{};
  }

  /// 種類に対応するロックの中で処理を実行します。
  ///
  /// 隔離は隔離のロック、ドロップ履歴は履歴のロックを取ります。キューは、
  /// 呼び出し側がキュー消化の排他を持つか、キュー消化を始める前に呼ぶため、
  /// ロックを取りません。
  ///
  /// [kind] Box の種類。
  /// [action] ロックの中で実行する処理。
  ///
  /// Returns: [action] の戻り値。
  ///
  /// Throws:
  ///   * [TimeoutException] ロックを上限時間内に取得できなかった場合。
  Future<T> _runWithStorageLock<T>(
    ProxyStorageBox kind,
    Future<T> Function() action,
  ) {
    return switch (kind) {
      ProxyStorageBox.quarantine =>
        _quarantineLock.synchronized(action, timeout: _storageLockTimeout),
      ProxyStorageBox.droppedRequests =>
        _droppedRequestLock.synchronized(action, timeout: _storageLockTimeout),
      _ => action(),
    };
  }

  /// 旧平文 Box（キュー・隔離・ドロップ履歴）を移行するか、遅らせる準備をします。
  ///
  /// 通常は、再送を始める前のここで移行します。隔離とドロップ履歴は、`start()` を
  /// 待たずに呼ばれた API と重ならないよう、対応するロックの中で移行します。
  /// このインスタンスで暗号化鍵を生成した場合は、鍵の書き込みがディスクへ
  /// 確定するのを待つため、旧 Box を開いてキーの一覧を持つだけにします。移行は
  /// 待ち時間の後、稼働中に行います。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [openedBoxes] 新たに開いた Box を記録する一覧。失敗時に閉じるために使います。
  Future<void> _prepareLegacyMigration(
    String directoryPath,
    List<BoxBase> openedBoxes,
  ) async {
    for (final entry in _legacyBoxNames.entries) {
      final kind = entry.key;
      final legacyName = entry.value;
      if (!await Hive.boxExists(legacyName, path: directoryPath)) {
        continue;
      }

      final legacyBox = await _openBoxTracked(legacyName, openedBoxes);
      if (legacyBox.isEmpty) {
        // 移す記録が無いため、待たずに片付ける
        await _closeAndDeleteLegacyBox(legacyBox, legacyName, directoryPath);
        continue;
      }

      if (_encryptionKeyGeneratedStopwatch == null) {
        await _runWithStorageLock(kind, () async {
          await _copyLegacyBox(kind, legacyBox, _encryptedBoxFor(kind)!);
          if (kind == ProxyStorageBox.droppedRequests) {
            _unacknowledgedDroppedCount = null;
          }
          await _closeAndDeleteLegacyBox(legacyBox, legacyName, directoryPath);
        });
        continue;
      }

      _setLegacyBox(kind, legacyBox);
      _pendingLegacyKeys[kind] =
          legacyBox.keys.map((key) => key.toString()).toSet();
    }
  }

  /// 旧平文 Box の記録を、キーを保ったまま暗号化 Box へ書き写し、旧 Box を空にします。
  ///
  /// 旧 Box を空にする前に失敗した場合は、二重にならないよう書き写したキーを
  /// 暗号化 Box から消してから例外を送出します。消せなかったキーは、旧 Box が
  /// 空になるまで [_pendingLegacyKeys] で対象から外します。
  ///
  /// [kind] 書き写す Box の種類。
  /// [legacyBox] 書き写す旧平文 Box。
  /// [targetBox] 書き写し先の暗号化 Box。
  Future<void> _copyLegacyBox(
    ProxyStorageBox kind,
    Box legacyBox,
    Box targetBox,
  ) async {
    final copiedKeys = <dynamic>[];
    try {
      for (final key in legacyBox.keys.toList()) {
        final value = legacyBox.get(key);
        if (value == null) {
          continue;
        }
        await targetBox.put(key, value);
        copiedKeys.add(key);
      }
      await targetBox.flush();
      await _storageTestHooks?.beforeLegacyBoxCleared?.call(kind);
      await legacyBox.clear();
    } catch (_) {
      // 旧 Box に記録が残っている場合だけ、書き写した分を消す。
      // 空になっている場合は、書き写した分が唯一の記録のため残す。
      if (legacyBox.isOpen && legacyBox.isNotEmpty && targetBox.isOpen) {
        try {
          await targetBox.deleteAll(copiedKeys);
        } catch (_) {
          // 消せなかったキーは、旧 Box が空になるまで対象から外して扱う
        }
      }
      rethrow;
    }
  }

  /// 空にした旧平文 Box を閉じ、ファイルを削除します。
  ///
  /// 中身は空にしてあるため、削除に失敗しても処理は続け、イベントで知らせます。
  ///
  /// [legacyBox] 閉じる旧平文 Box。
  /// [legacyName] 旧平文 Box の名前。
  /// [directoryPath] Hive の保存先ディレクトリ。
  Future<void> _closeAndDeleteLegacyBox(
    Box legacyBox,
    String legacyName,
    String directoryPath,
  ) async {
    if (legacyBox.isOpen) {
      await legacyBox.close();
    }

    try {
      await Hive.deleteBoxFromDisk(legacyName, path: directoryPath);
    } catch (error) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'operation': 'legacyStorageDelete',
        'box': legacyName,
        'error': error.toString(),
      });
    }
  }

  /// 遅らせた移行を始めるまでの残り時間を返します。
  ///
  /// 端末の時計を戻しても遅れないよう、鍵を生成してからの経過時間で求めます。
  Duration get _deferredMigrationRemaining {
    final delay = _storageTestHooks?.deferredMigrationDelay ??
        _defaultDeferredMigrationDelay;
    final remaining =
        delay - (_encryptionKeyGeneratedStopwatch?.elapsed ?? delay);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// 移行を待っている旧平文 Box があれば、遅らせた移行を予約します。
  void _scheduleDeferredMigration() {
    _deferredMigrationTimer?.cancel();
    _deferredMigrationTimer = null;
    if (!_hasPendingLegacyMigration) {
      return;
    }

    _deferredMigrationTimer = Timer(_deferredMigrationRemaining, () {
      _deferredMigrationTimer = null;
      if (_deferredMigrationRemaining > Duration.zero) {
        // タイマーは計測した経過時間よりわずかに早く発火し得るため、残りを予約し直す
        _scheduleDeferredMigration();
        return;
      }
      // ignore: discarded_futures
      _runDeferredMigration();
    });
  }

  /// 待ち時間を過ぎていれば、遅らせた移行を実行します。
  ///
  /// 予約したタイマーと、5 秒ごとのキュー消化の定期処理から呼びます。失敗した
  /// 場合は旧平文 Box を残し、次の定期処理で試み直します。定期処理はこの移行を
  /// 待ってからキュー消化を始めるため、失敗し続けても再送は止まりません。移行した
  /// 場合は、移した分が保持上限を超えていないかを続けて判定します。例外は
  /// 送出しません。
  Future<void> _runDeferredMigration() async {
    if (!_hasPendingLegacyMigration ||
        !_isRunning ||
        _isStopping ||
        _deferredMigrationFuture != null ||
        _deferredMigrationRemaining > Duration.zero) {
      return;
    }

    final migration = _migrateDeferredLegacyBoxes();
    _deferredMigrationFuture = migration;
    var migrated = false;
    try {
      migrated = await migration;
    } finally {
      if (identical(_deferredMigrationFuture, migration)) {
        _deferredMigrationFuture = null;
      }
    }

    // 次の追加や 1 時間ごとの判定を待たずに、移した分の保持上限を判定する
    if (migrated && _isRunning && !_isStopping) {
      await _enforceRetentionLimits();
    }
  }

  /// 移行を待っている旧平文 Box を、キュー消化と同じ排他の中で移行します。
  ///
  /// 実行中のキュー消化が終わるのを待ち、旧 Box を空にするまで次の消化を
  /// 始めません。隔離の移行は隔離のロック、ドロップ履歴の移行は履歴のロックを、
  /// それぞれ旧 Box を空にするまで保持します。失敗した場合（ロックを取れなかった
  /// 場合を含む）は何も変えず、次の定期処理で試み直します。
  ///
  /// Returns: 1 つ以上の旧平文 Box を移行した場合は `true`。
  Future<bool> _migrateDeferredLegacyBoxes() async {
    var migrated = false;
    try {
      await _queueDrainLock.synchronized(() async {
        for (final kind in _legacyBoxNames.keys) {
          if (!_isRunning || _isStopping) {
            // 書き写しを始めていなければ、停止を待たせずに取り消す
            return;
          }
          if (_legacyBoxFor(kind) == null) {
            continue;
          }

          if (await _runWithStorageLock(
            kind,
            () => _migrateDeferredLegacyBox(kind),
          )) {
            migrated = true;
          }
        }
      }, timeout: _storageLockTimeout);
    } on TimeoutException {
      // ロックを取れなかった場合は何も変えず、次の定期処理で試み直す
    } catch (error) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'operation': 'legacyStorageMigration',
        'error': error.toString(),
      });
    }
    return migrated;
  }

  /// 移行を待っている旧平文 Box を 1 つ移行します。対応するロックの中で呼びます。
  ///
  /// [kind] 移行する Box の種類。
  ///
  /// Returns: 移行した場合は `true`。停止中のため取り消した場合と、全削除などで
  ///   既に片付いていた場合は `false`。
  ///
  /// Throws:
  ///   * [StateError] 旧平文 Box か暗号化 Box が閉じていて移行できない場合。
  Future<bool> _migrateDeferredLegacyBox(ProxyStorageBox kind) async {
    if (!_isRunning || _isStopping) {
      return false;
    }

    final legacyBox = _legacyBoxFor(kind);
    if (legacyBox == null) {
      return false;
    }

    final targetBox = _encryptedBoxFor(kind);
    final directoryPath = _hiveDirectoryPath;
    if (targetBox == null ||
        directoryPath == null ||
        !legacyBox.isOpen ||
        !targetBox.isOpen) {
      throw StateError('Storage for ${kind.name} is not open');
    }

    _deferredMigrationCopying = true;
    try {
      await _copyLegacyBox(kind, legacyBox, targetBox);
      _setLegacyBox(kind, null);
      _pendingLegacyKeys.remove(kind);
      if (kind == ProxyStorageBox.droppedRequests) {
        _unacknowledgedDroppedCount = null;
      }
      await _closeAndDeleteLegacyBox(
        legacyBox,
        _legacyBoxNames[kind]!,
        directoryPath,
      );
      return true;
    } finally {
      _deferredMigrationCopying = false;
    }
  }

  /// 移行を待っている旧平文 Box を空にして片付けます。
  ///
  /// 全削除の API から、対応するロックの中で呼びます。
  ///
  /// [kind] 片付ける Box の種類。
  Future<void> _clearLegacyBox(ProxyStorageBox kind) async {
    final legacyBox = _legacyBoxFor(kind);
    if (legacyBox == null) {
      return;
    }

    if (legacyBox.isOpen) {
      await legacyBox.clear();
    }
    _setLegacyBox(kind, null);
    _pendingLegacyKeys.remove(kind);
    if (kind == ProxyStorageBox.droppedRequests) {
      _unacknowledgedDroppedCount = null;
    }

    final directoryPath = _hiveDirectoryPath;
    if (directoryPath != null) {
      await _closeAndDeleteLegacyBox(
        legacyBox,
        _legacyBoxNames[kind]!,
        directoryPath,
      );
    }
  }

  /// 暗号化 Box と、移行を待っている旧平文 Box の記録を保存順に並べて返します。
  ///
  /// 旧平文 Box にもある同じキーの記録は、暗号化 Box の側から外します。
  /// 処理を譲る間に移行が終わっても一覧から抜けないよう、先に両方の Box の
  /// キーと値を同期的に控えます。大量の記録で UI の isolate を止めないよう、
  /// 控えた記録を読み解く間は一定件数ごとに処理を譲ります。
  ///
  /// [kind] Box の種類。
  /// [timestampField] 保存時刻を持つ項目名。
  ///
  /// Returns: 保存順に並べた記録。
  Future<List<StoredEntry>> _collectStoredEntries(
    ProxyStorageBox kind,
    String timestampField,
  ) async {
    final snapshot = <({String key, Object? data, bool pendingMigration})>[];
    final excludedKeys = _excludedLegacyKeys(kind);

    final box = _encryptedBoxFor(kind);
    if (box != null && box.isOpen) {
      for (final key in box.keys) {
        final keyString = key.toString();
        if (!excludedKeys.contains(keyString)) {
          snapshot.add((
            key: keyString,
            data: box.get(key),
            pendingMigration: false,
          ));
        }
      }
    }

    final legacyBox = _legacyBoxFor(kind);
    if (legacyBox != null && legacyBox.isOpen) {
      for (final key in legacyBox.keys) {
        snapshot.add((
          key: key.toString(),
          data: legacyBox.get(key),
          pendingMigration: true,
        ));
      }
    }

    final entries = <StoredEntry>[];
    for (var index = 0; index < snapshot.length; index++) {
      final item = snapshot[index];
      final data = item.data;
      if (data is Map) {
        entries.add(StoredEntry.fromData(
          key: item.key,
          data: data,
          timestampField: timestampField,
          pendingMigration: item.pendingMigration,
        ));
      }

      if ((index + 1) % _storedEntryYieldInterval == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    entries.sort(compareStoredEntries);
    return entries;
  }

  /// 暗号化 Box の記録を保存順に並べて返します。
  ///
  /// 移行を待っている旧平文 Box と同じキーの記録は含めません。ロックの中で
  /// 使うため、処理を譲りません。
  ///
  /// [kind] Box の種類。
  /// [box] 対象の暗号化 Box。
  /// [timestampField] 保存時刻を持つ項目名。
  ///
  /// Returns: 保存順に並べた記録。
  List<StoredEntry> _sortedEncryptedEntries(
    ProxyStorageBox kind,
    Box box,
    String timestampField,
  ) {
    final excludedKeys = _excludedLegacyKeys(kind);
    final entries = <StoredEntry>[];
    for (final key in box.keys) {
      final keyString = key.toString();
      if (excludedKeys.contains(keyString)) {
        continue;
      }

      final data = box.get(key);
      entries.add(StoredEntry.fromData(
        key: keyString,
        data: data is Map ? data : const {},
        timestampField: timestampField,
      ));
    }

    entries.sort(compareStoredEntries);
    return entries;
  }

  /// 暗号化 Box と、移行を待っている旧平文 Box の記録の件数を返します。
  ///
  /// [kind] Box の種類。
  ///
  /// Returns: 同じキーを二重に数えない件数。開いていない Box は 0 件とします。
  int _countStoredEntries(ProxyStorageBox kind) {
    var count = 0;
    final box = _encryptedBoxFor(kind);
    if (box != null && box.isOpen) {
      count += box.length;
      final excludedKeys = _excludedLegacyKeys(kind);
      if (excludedKeys.isNotEmpty) {
        count -= excludedKeys.where(box.containsKey).length;
      }
    }

    final legacyBox = _legacyBoxFor(kind);
    if (legacyBox != null && legacyBox.isOpen) {
      count += legacyBox.length;
    }
    return count;
  }

  /// 隔離とドロップ履歴の保持上限を判定し、超えた分を取り除いてから圧縮します。
  ///
  /// 起動時、遅らせた移行の後、1 時間ごとの定期処理から呼びます。ロックを
  /// 上限時間内に取れない場合は何も変えず、次の定期処理で判定します。
  /// 例外は送出しません。
  Future<void> _enforceRetentionLimits() async {
    try {
      await _quarantineLock.synchronized(() async {
        final box = _quarantinedRequestBox;
        if (box != null && box.isOpen) {
          await _enforceQuarantineLimits(box);
        }
      }, timeout: _storageLockTimeout);
    } on TimeoutException {
      // ロックを取れなかった場合は、次の定期処理で判定する
    } catch (error) {
      _emitRetentionError(error);
    }

    try {
      await _droppedRequestLock.synchronized(() async {
        final box = _droppedRequestBox;
        if (box != null && box.isOpen) {
          await _enforceDroppedRequestLimits(box);
        }
      }, timeout: _storageLockTimeout);
    } on TimeoutException {
      // ロックを取れなかった場合は、次の定期処理で判定する
    } catch (error) {
      _emitRetentionError(error);
    }

    // 削除した記録はファイルに論理削除のフレームとして残るため、ロックの外で圧縮する
    for (final box in [_quarantinedRequestBox, _droppedRequestBox]) {
      if (box == null || !box.isOpen) {
        continue;
      }
      try {
        await box.compact();
      } catch (error) {
        _emitRetentionError(error);
      }
    }
  }

  /// 保持上限の処理の失敗をイベントで知らせます。
  ///
  /// [error] 起きたエラー。
  void _emitRetentionError(Object error) {
    _emitEvent(ProxyEventType.errorOccurred, '', {
      'operation': 'retentionLimit',
      'error': error.toString(),
    });
  }

  /// 隔離の保持上限（期間・件数・合計バイト数）を超えた分を、ドロップ履歴へ
  /// 記録してから取り除きます。隔離のロックの中で呼びます。
  ///
  /// 取り除く記録を先にすべて決めてから、履歴へまとめて記録し、隔離からまとめて
  /// 削除します。1 件ごとに履歴を読み直さないためです。
  ///
  /// [box] 隔離の暗号化 Box。
  /// [protectedKey] 追い出さないキー。直前に隔離した記録を指定します。
  Future<void> _enforceQuarantineLimits(Box box, {String? protectedKey}) async {
    final config = _config;
    if (config == null) {
      return;
    }

    final entries = _sortedEncryptedEntries(
      ProxyStorageBox.quarantine,
      box,
      'quarantinedAt',
    );
    final evictions = <_QuarantineEviction>[];
    final retained = <StoredEntry>[];

    final retention = config.quarantineRetention;
    final threshold =
        retention > Duration.zero ? DateTime.now().subtract(retention) : null;
    for (final entry in entries) {
      final savedAt = entry.savedAt;
      final isExpired = threshold != null &&
          entry.key != protectedKey &&
          savedAt != null &&
          savedAt.isBefore(threshold);
      if (isExpired) {
        evictions.add((entry: entry, dropReason: _quarantineExpiredDropReason));
      } else {
        retained.add(entry);
      }
    }

    final maxCount = config.quarantineMaxCount;
    final maxBytes = config.quarantineMaxBytes;
    var remainingCount = retained.length;
    var remainingBytes = maxBytes > 0
        ? retained.fold<int>(
            0,
            (sum, entry) => sum + _estimateQuarantinedSize(entry.data),
          )
        : 0;
    for (final entry in retained) {
      final overCount = maxCount > 0 && remainingCount > maxCount;
      final overBytes = maxBytes > 0 && remainingBytes > maxBytes;
      if (!overCount && !overBytes) {
        break;
      }
      if (entry.key == protectedKey) {
        continue;
      }

      evictions.add((entry: entry, dropReason: _quarantineLimitDropReason));
      remainingCount--;
      if (maxBytes > 0) {
        remainingBytes -= _estimateQuarantinedSize(entry.data);
      }
    }

    if (evictions.isNotEmpty) {
      await _evictQuarantinedRequests(box, evictions);
    }
  }

  /// 隔離の記録をまとめてドロップ履歴へ記録してから取り除き、イベントで知らせます。
  ///
  /// 履歴のロックを 1 回だけ取ってまとめて記録し、履歴の保持上限の判定も
  /// 1 回にします。
  ///
  /// [box] 隔離の暗号化 Box。
  /// [evictions] 取り除く記録と、履歴に残す理由。
  Future<void> _evictQuarantinedRequests(
    Box box,
    List<_QuarantineEviction> evictions,
  ) async {
    final recorded = await _recordDroppedRequests([
      for (final eviction in evictions)
        (
          data: eviction.entry.data,
          statusCode: eviction.entry.data['statusCode'] as int? ?? 0,
          dropReason: eviction.dropReason,
          errorMessage: eviction.entry.data['errorMessage'] as String? ?? '',
        ),
    ]);
    if (!recorded) {
      // 履歴へ記録できない場合は、記録の無い削除を避けるため取り除かない
      return;
    }

    await box.deleteAll(evictions.map((eviction) => eviction.entry.key));
    for (final eviction in evictions) {
      final data = eviction.entry.data;
      _emitEvent(ProxyEventType.requestDropped, data['url'] as String? ?? '', {
        'statusCode': data['statusCode'] as int? ?? 0,
        'dropReason': eviction.dropReason,
        'quarantineId': eviction.entry.key,
      });
    }
  }

  /// ドロップ履歴の保持上限（期間・件数）を超えた分を取り除きます。
  /// 履歴のロックの中で呼びます。
  ///
  /// 期間は確認済みかどうかを問わず適用し、件数は確認済みの古いものから
  /// 取り除きます。未確認の履歴は件数では取り除きません。
  ///
  /// [box] ドロップ履歴の暗号化 Box。
  Future<void> _enforceDroppedRequestLimits(Box box) async {
    final config = _config;
    if (config == null) {
      return;
    }

    final entries = _sortedEncryptedEntries(
      ProxyStorageBox.droppedRequests,
      box,
      'droppedAt',
    );
    final keysToDelete = <String>[];
    final retained = <StoredEntry>[];

    final retention = config.droppedRequestRetention;
    final threshold =
        retention > Duration.zero ? DateTime.now().subtract(retention) : null;
    for (final entry in entries) {
      final savedAt = entry.savedAt;
      if (threshold != null && savedAt != null && savedAt.isBefore(threshold)) {
        keysToDelete.add(entry.key);
      } else {
        retained.add(entry);
      }
    }

    final maxCount = config.droppedRequestMaxCount;
    var excess = maxCount > 0 ? retained.length - maxCount : 0;
    for (final entry in retained) {
      if (excess <= 0) {
        break;
      }
      if (entry.data['acknowledged'] != true) {
        continue;
      }
      keysToDelete.add(entry.key);
      excess--;
    }

    if (keysToDelete.isEmpty) {
      return;
    }
    await box.deleteAll(keysToDelete);
    _unacknowledgedDroppedCount = null;
  }

  /// 隔離する記録の大きさを、本文とヘッダの名前・値、残した応答本文の
  /// 先頭から概算します。
  ///
  /// [data] 隔離する記録。
  ///
  /// Returns: 概算のバイト数。
  int _estimateQuarantinedSize(Map data) {
    var size = 0;
    final body = data['body'];
    if (body is List) {
      size += body.length;
    }

    final headers = data['headers'];
    if (headers is Map) {
      for (final header in headers.entries) {
        size += header.key.toString().length + header.value.toString().length;
      }
    }

    final preview = data['responseBodyPreview'];
    if (preview is String) {
      size += utf8.encode(preview).length;
    }
    return size;
  }

  /// 一覧で返すヘッダのうち、機密情報を含み得るものの値をマスクします。
  ///
  /// 名前を小文字にして `_` を `-` とみなし、[_sensitiveHeaderNames] と一致するか、
  /// [_sensitiveHeaderNameFragments] のいずれかを含む場合にマスクします。
  /// 設定されたべき等性キーのヘッダはマスクしません。
  ///
  /// [headers] 保存されているヘッダ。
  ///
  /// Returns: マスクしたヘッダ。
  Map<String, String> _maskSensitiveHeaders(Map<String, String> headers) {
    final idempotencyHeaderName = _normalizeHeaderNameForMasking(
      _config?.idempotencyHeaderName ?? _defaultIdempotencyHeaderName,
    );

    return headers.map((name, value) {
      final normalizedName = _normalizeHeaderNameForMasking(name);
      if (normalizedName == idempotencyHeaderName) {
        return MapEntry(name, value);
      }

      final isSensitive = _sensitiveHeaderNames.contains(normalizedName) ||
          _sensitiveHeaderNameFragments.any(normalizedName.contains);
      return MapEntry(name, isSensitive ? _maskedHeaderValue : value);
    });
  }

  /// マスクの判定に使うため、ヘッダ名を小文字にして `_` を `-` にそろえます。
  ///
  /// [name] ヘッダ名。
  ///
  /// Returns: 判定用の名前。
  String _normalizeHeaderNameForMasking(String name) {
    return name.toLowerCase().replaceAll('_', '-');
  }

  /// 復旧 API の本体です。初期化のロックを保持したまま実行します。
  ///
  /// ロックは再入できないため、ここから `_ensure` で始まる関数を呼んではいけません。
  ///
  /// Returns: 復旧の結果。
  Future<EncryptedStorageRecoveryResult> _runStorageRecovery() async {
    // ロックを待つ間に起動が始まった場合は、開いた Box を消さないよう何もしない
    if (_activeInstances.isNotEmpty) {
      return const EncryptedStorageRecoveryResult.rejected(
        StorageRecoveryRejection.proxyActive,
      );
    }

    if (!Hive.isAdapterRegistered(0)) {
      await Hive.initFlutter();
    }

    final portPreferenceBox = await Hive.openBox(_portPreferenceBoxName);
    _portPreferenceBox = portPreferenceBox;
    final directoryPath = _resolveHiveDirectoryPath(portPreferenceBox);

    // 起動時と同じ、時間の上限ありの照合で判定する
    final inspection = await inspectEncryptedStorage(
      directoryPath: directoryPath,
      boxNames: _encryptedBoxNames,
      keyReader: _encryptionKeyReader,
      scanTimeLimit: _storageTestHooks?.verificationTimeLimit ??
          _defaultStorageVerificationTimeLimit,
    );

    switch (inspection.keyRead.state) {
      case EncryptionKeyState.temporarilyUnavailable:
        return const EncryptedStorageRecoveryResult.rejected(
          StorageRecoveryRejection.temporarilyUnavailable,
        );
      case EncryptionKeyState.present:
        return _recoverEncryptedBoxesWithKey(directoryPath, inspection);
      case EncryptionKeyState.missing:
      case EncryptionKeyState.unreadable:
      case EncryptionKeyState.invalid:
        return _recoverEncryptedBoxesWithoutKey(directoryPath, inspection);
    }
  }

  /// 鍵を読めた場合の復旧です。鍵を残し、問題のある Box を Box ごとに扱います。
  ///
  /// Box を閉じた後は、途中で失敗しても共有していた初期化の結果を捨てて保存領域の
  /// 世代を進めます。ファイルが一部変わった状態を、他のインスタンスが古い状態の
  /// まま使い続けないためです。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [inspection] 暗号化 Box の照合結果。
  ///
  /// Returns: 復旧の結果。
  Future<EncryptedStorageRecoveryResult> _recoverEncryptedBoxesWithKey(
    String directoryPath,
    StorageInspection inspection,
  ) async {
    final hasBusinessProblem = _encryptedBoxNames.keys.any((box) =>
        box != ProxyStorageBox.cookies &&
        failureForCheckResult(
              inspection.results[box] ?? StorageBoxCheckResult.empty,
            ) !=
            null);
    if (!hasBusinessProblem) {
      return const EncryptedStorageRecoveryResult.rejected(
        StorageRecoveryRejection.startWillSucceed,
      );
    }

    // 照合の間に始まった起動は、段階 2 の結果を使う前にこのロックを通って Box と
    // 保存領域の世代を確かめ直す（_ensureDataStage）。復旧の後に段階 1 から
    // やり直すため、利用者が同意した復旧を無駄にしないよう拒否せずに進める

    try {
      await _closeAllProxyBoxes();

      // Box を閉じた後のファイルで照合し直してから扱いを決める。照合を打ち切った
      // Box は起動時より長い上限（Box ごとに 2 分）で走査し、作り直す位置も
      // 閉じた後のファイルから求める
      final keyCrc = hiveKeyCrc(inspection.keyRead.key!);
      final results =
          Map<ProxyStorageBox, StorageBoxCheckResult>.of(inspection.results);
      final offsets = <ProxyStorageBox, int>{};
      final rescannedBoxes = <ProxyStorageBox>{};
      for (final entry in _encryptedBoxNames.entries) {
        final initialResult = results[entry.key];
        if (initialResult != StorageBoxCheckResult.aborted &&
            initialResult != StorageBoxCheckResult.corrupted) {
          continue;
        }

        final verification = await verifyEncryptedBox(
          directoryPath: directoryPath,
          box: entry.key,
          boxName: entry.value,
          keyCrc: keyCrc,
          scanTimeLimit: _recoveryVerificationTimeLimit,
        );
        if (verification.status == HiveBoxVerificationStatus.aborted) {
          // 異常に大きなファイルで戻らなくならないよう打ち切る。扱いを決める
          // 前のため、何も削除・作り直ししていない
          return const EncryptedStorageRecoveryResult.rejected(
            StorageRecoveryRejection.verificationTimedOut,
          );
        }
        results[entry.key] = checkResultForVerification(verification.status);
        final offset = verification.matchingFrameOffset;
        if (offset != null) {
          offsets[entry.key] = offset;
        }
        if (initialResult == StorageBoxCheckResult.aborted) {
          rescannedBoxes.add(entry.key);
        }
      }

      final deletedBoxes = <ProxyStorageBox>{};
      final rebuiltBoxes = <ProxyStorageBox>{};
      final keptBoxes = <ProxyStorageBox>{};
      for (final entry in _encryptedBoxNames.entries) {
        final box = entry.key;
        final boxName = entry.value;
        switch (results[box]) {
          case StorageBoxCheckResult.mismatch:
            await Hive.deleteBoxFromDisk(boxName, path: directoryPath);
            deletedBoxes.add(box);
          case StorageBoxCheckResult.corrupted:
            await rebuildHiveBoxFromOffset(
              directoryPath,
              boxName,
              offsets[box]!,
            );
            rebuiltBoxes.add(box);
          case StorageBoxCheckResult.noMismatch
              when rescannedBoxes.contains(box):
            // 鍵と一致する記録が無く、開けば Hive も同じく切り詰めるため失うものは無い。
            // 残すと、再試行した start() が再び照合打ち切りで失敗し続ける
            await truncateHiveBox(directoryPath, boxName);
            rebuiltBoxes.add(box);
          default:
            // 中身の無い Box は「残した」とは扱わない
            if (inspection.contents[box] == true) {
              keptBoxes.add(box);
            }
        }
      }

      await _deleteLeftoverCompactionFiles(directoryPath);
      return EncryptedStorageRecoveryResult(
        performed: true,
        deletedBoxes: deletedBoxes,
        rebuiltBoxes: rebuiltBoxes,
        keptBoxes: keptBoxes,
      );
    } finally {
      _resetStorageStateAfterRecovery();
    }
  }

  /// 使える鍵が無い状態が続く場合の復旧です。暗号化 Box をすべて削除してから
  /// 鍵を削除します。
  ///
  /// Box を閉じた後は、途中で失敗しても共有していた初期化の結果を捨てて保存領域の
  /// 世代を進めます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [inspection] 暗号化 Box の照合結果。
  ///
  /// Returns: 復旧の結果。
  Future<EncryptedStorageRecoveryResult> _recoverEncryptedBoxesWithoutKey(
    String directoryPath,
    StorageInspection inspection,
  ) async {
    // Cookie Box だけに中身がある場合は、start() が破棄して続けるため消さない
    if (!inspection.hasBusinessContent) {
      return const EncryptedStorageRecoveryResult.rejected(
        StorageRecoveryRejection.startWillSucceed,
      );
    }

    // 照合の間に始まった起動は、段階 2 の結果を使う前にこのロックを通って Box と
    // 保存領域の世代を確かめ直す（_ensureDataStage）。復旧の後に段階 1 から
    // やり直すため、利用者が同意した復旧を無駄にしないよう拒否せずに進める

    try {
      await _closeAllProxyBoxes();

      final deletedBoxes = <ProxyStorageBox>{};
      for (final entry in _encryptedBoxNames.entries) {
        if (findHiveBoxFile(directoryPath, entry.value) != null) {
          deletedBoxes.add(entry.key);
        }
        await Hive.deleteBoxFromDisk(entry.value, path: directoryPath);
      }
      // 応答キャッシュと WebStorage の写しは結果の一覧に含めないが、鍵と一緒に
      // 使えなくなるため消す
      await _deleteEncryptedCacheBox(directoryPath);
      await _deleteEncryptedWebStorageBox(directoryPath);
      // 暗号化 Box を消し終えてから鍵を消し、鍵だけが無い状態を作らない
      await _keyStorage.delete(_cookieEncryptionKeyStorageKey);

      await _deleteLeftoverCompactionFiles(directoryPath);
      return EncryptedStorageRecoveryResult(
        performed: true,
        deletedBoxes: deletedBoxes,
        keyDeleted: true,
      );
    } finally {
      _resetStorageStateAfterRecovery();
    }
  }

  /// 削除や作り直しの前に、proxy の Box をすべて閉じてフィールドを `null` に戻します。
  ///
  /// 別のインスタンスが開いている暗号化 Box も、ファイルを置き換える前に閉じます。
  /// 閉じる処理は実行中の自動圧縮の終了を待ちます。
  Future<void> _closeAllProxyBoxes() async {
    await _cacheStore?.close();
    final boxes = <Box?>[
      _queueBox,
      _cookieBox,
      _portPreferenceBox,
      _webStorageBox,
      _idempotencyBox,
      _droppedRequestBox,
      _quarantinedRequestBox,
      _legacyQueueBox,
      _legacyQuarantineBox,
      _legacyDroppedRequestBox,
    ];
    for (final box in boxes) {
      if (box != null && box.isOpen) {
        await box.close();
      }
    }

    for (final boxName in _encryptedBoxNames.values) {
      if (Hive.isBoxOpen(boxName)) {
        await Hive.box(boxName).close();
      }
    }
    // 別のインスタンスが開いている応答キャッシュも、ファイルを消す前に閉じる
    await ResponseCacheStore.closeAllOpen();

    _cacheStore = null;
    _cacheTotalBytes = null;
    _queueBox = null;
    _clearQueueEntryBytes();
    _cookieBox = null;
    _portPreferenceBox = null;
    _webStorageBox = null;
    _idempotencyBox = null;
    _droppedRequestBox = null;
    _quarantinedRequestBox = null;
    _legacyQueueBox = null;
    _legacyQuarantineBox = null;
    _legacyDroppedRequestBox = null;
  }

  /// `.hive` がある暗号化 Box に残った `.hivec` を削除します。
  ///
  /// 作り直しの置き換えの前に落ちた場合の残骸です。開いている Box の自動圧縮も
  /// `.hivec` を使うため、Box をすべて閉じた後に呼びます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  Future<void> _deleteLeftoverCompactionFiles(String directoryPath) async {
    for (final boxName in _encryptedBoxNames.values) {
      final hiveFile =
          File('$directoryPath${Platform.pathSeparator}$boxName.hive');
      final compactedFile =
          File('$directoryPath${Platform.pathSeparator}$boxName.hivec');
      if (await hiveFile.exists() && await compactedFile.exists()) {
        await compactedFile.delete();
      }
    }
  }

  /// 復旧の後、プロセスを再起動せずに `start()` できるよう、共有していた
  /// 初期化の結果を捨てます。
  ///
  /// ロックを待っている実行中の段階は、その実行で改めて照合するため残します。
  void _resetStorageStateAfterRecovery() {
    if (_keyStageCompleted) {
      _keyStageFuture = null;
      _keyStageCompleted = false;
    }
    if (_dataStageCompleted) {
      _dataStageFuture = null;
      _dataStageCompleted = false;
    }
    _storageEncryptionKey = null;
    _currentQueueOwner = null;
    _hiveDirectoryPath = null;
    _pendingLegacyKeys.clear();
    // 復旧前の件数を返さないよう、未確認件数のキャッシュを捨てる
    _unacknowledgedDroppedCount = null;
    _keyStageGeneration = null;
    // 別のインスタンスが古い鍵のまま段階 2 を進めないよう、保存領域の世代を進める
    _storageGeneration++;
  }

  /// サーバ起動時に使用するポートを解決します。
  ///
  /// 優先ポートが指定されている場合はまずそちらを試し、失敗時は自動割当にフォールバックします。
  /// 直前の成功ポートが記録されている場合は、それも優先的に試します。
  Future<HttpServer> _bindServer(
    shelf.Handler handler, {
    int? priorPort,
  }) async {
    final candidates = <int>{};

    if (_config!.port > 0) {
      candidates.add(_config!.port);
    } else {
      // 再バインドでは WebView が保持しているポートの維持を最優先にする
      if (priorPort != null && priorPort > 0) {
        candidates.add(priorPort);
      }

      if (_config!.preferredPort > 0) {
        candidates.add(_config!.preferredPort);
      }

      final persistedPort = await _loadPersistedPortForHost(_config!.host);
      if (persistedPort != null && persistedPort > 0) {
        candidates.add(persistedPort);
      }

      candidates.add(0);
    }

    final attemptedPorts = candidates.toList(growable: false);
    PortBindException? lastBindFailure;

    for (final port in attemptedPorts) {
      try {
        final server = await shelf_io.serve(
          handler,
          _config!.host,
          port,
        );
        await _persistBoundPort(server.port);
        return server;
      } on SocketException catch (e) {
        lastBindFailure = PortBindException(port, e.message);
        if (port == 0 || _config!.port > 0) {
          throw lastBindFailure;
        }
      } on OSError catch (e) {
        lastBindFailure = PortBindException(port, e.message);
        if (port == 0 || _config!.port > 0) {
          throw lastBindFailure;
        }
      }
    }

    if (lastBindFailure != null) {
      throw lastBindFailure;
    }

    throw ProxyStartException(
        'Failed to bind proxy server to any candidate port', null);
  }

  /// 指定されたホストに対して、直前に成功したポートを読み込みます。
  Future<int?> _loadPersistedPortForHost(String host) async {
    if (_portPreferenceBox == null || !_portPreferenceBox!.isOpen) {
      return null;
    }

    final storageKey = _portPreferenceStorageKey(host);
    final persistedValue = _portPreferenceBox!.get(storageKey);
    if (persistedValue is int) {
      return persistedValue;
    }
    if (persistedValue is String) {
      final parsedPort = int.tryParse(persistedValue);
      if (parsedPort != null && parsedPort > 0) {
        return parsedPort;
      }
    }
    return null;
  }

  /// 指定されたホストに対して、直前に成功したポートを保存します。
  Future<void> _persistBoundPort(int port) async {
    if (_portPreferenceBox == null || !_portPreferenceBox!.isOpen) {
      return;
    }

    await _portPreferenceBox!
        .put(_portPreferenceStorageKey(_config!.host), port);
  }

  /// ホストごとの永続化キーを生成します。
  ///
  /// [host] 待ち受けるホスト。
  ///
  /// Returns: Hive のキーの上限に収めた永続化キー。
  String _portPreferenceStorageKey(String host) => toHiveKey('host:$host');

  /// Cookie 用ストレージを必要時に初期化します。
  ///
  /// 保存領域の初期化の段階 1 を待ちます。Cookie を読み書きする処理（Cookie API、
  /// 上流への転送・キュー再送・ウォームアップ）から呼ばれます。`start()` も
  /// 段階 2 の前に同じ段階 1 を待つため、同時に呼ばれても鍵の生成と Box の
  /// オープンが重ならないようにします。失敗した場合は、次の呼び出しで再試行します。
  ///
  /// Returns: 利用可能な Cookie Box。
  Future<Box> _ensureCookieStorageInitialized() async {
    final cookieBox = _cookieBox;
    if (_keyStageCompleted &&
        _keyStageGeneration == _storageGeneration &&
        cookieBox != null &&
        cookieBox.isOpen) {
      return cookieBox;
    }

    return _ensureKeyStage();
  }

  /// 保存領域の初期化の段階 1（鍵と Cookie Box）を実行します。
  ///
  /// 実行中または完了済みの段階 1 があればその結果を共有します。完了後に
  /// Cookie Box かポート設定 Box が閉じられていた場合と、復旧 API が保存領域を
  /// 変えていた場合（別のインスタンスの復旧を含む）は、改めて実行します。
  /// 失敗した場合は共有する結果を捨て、次の呼び出しで再試行できるようにします。
  /// 失敗は、待っている呼び出しそれぞれの zone で投げ直します。
  ///
  /// Returns: 段階 1 で開いた Cookie Box。
  Future<Box> _ensureKeyStage() async {
    final current = _keyStageFuture;
    final isStale = _keyStageCompleted &&
        (_keyStageGeneration != _storageGeneration ||
            [_cookieBox, _portPreferenceBox]
                .any((box) => box == null || !box.isOpen));
    if (current != null && !isStale) {
      return (await current).unwrap();
    }

    late final Future<_StageOutcome<Box>> stage;
    stage = _storageInitializationLock.synchronized(() async {
      try {
        final box = await _runKeyStage();
        if (identical(_keyStageFuture, stage)) {
          _keyStageCompleted = true;
        }
        return _StageOutcome<Box>.success(box);
      } catch (error, stackTrace) {
        if (identical(_keyStageFuture, stage)) {
          _keyStageFuture = null;
        }
        return _StageOutcome<Box>.failure(error, stackTrace);
      }
    });
    _keyStageFuture = stage;
    _keyStageCompleted = false;
    return (await stage).unwrap();
  }

  /// 段階 1 の本体です。
  ///
  /// ポート設定 Box を開いて Hive の保存先を特定し、暗号化 Box を開かずに
  /// secure storage の鍵と照合して、判定表に従います（Hive は鍵が合わない Box を
  /// 開くと中身を切り詰めるため）。そのうえで Cookie Box を開き、旧平文
  /// Cookie Box を移行します。
  ///
  /// 失敗した場合は、この呼び出しで開いた Box を閉じ、フィールドを `null` に
  /// 戻してから例外を送出します。
  ///
  /// 初期化のロックを保持したまま実行されます。ロックは再入できないため、
  /// ここから `_ensure` で始まる関数や Cookie を保存する関数を呼んではいけません。
  ///
  /// Returns: 開いた Cookie Box。
  ///
  /// Throws:
  ///   * [StorageIntegrityException] 判定表で起動失敗となった場合。
  Future<Box> _runKeyStage() async {
    if (!Hive.isAdapterRegistered(0)) {
      await Hive.initFlutter();
    }

    final openedBoxes = <BoxBase>[];
    try {
      final portPreferenceBox =
          await _openBoxTracked(_portPreferenceBoxName, openedBoxes);
      _portPreferenceBox = portPreferenceBox;
      final directoryPath = _resolveHiveDirectoryPath(portPreferenceBox);

      final inspection = await inspectEncryptedStorage(
        directoryPath: directoryPath,
        boxNames: _encryptedBoxNames,
        keyReader: _encryptionKeyReader,
        scanTimeLimit: _storageTestHooks?.verificationTimeLimit ??
            _defaultStorageVerificationTimeLimit,
      );
      final decision = decideStorageIntegrity(inspection);

      final Uint8List encryptionKey;
      switch (decision.action) {
        case StorageIntegrityAction.fail:
          throw _buildStorageIntegrityException(decision.failure!, inspection);
        case StorageIntegrityAction.open:
          encryptionKey = inspection.keyRead.key!;
        case StorageIntegrityAction.regenerateKey:
          encryptionKey = await _writeNewEncryptionKey(inspection);
          await _deleteEncryptedCacheBox(directoryPath);
          await _deleteEncryptedWebStorageBox(directoryPath);
        case StorageIntegrityAction.discardCookies:
          encryptionKey = inspection.keyRead.key!;
          await _discardCookieStorage(directoryPath, decision.failure!);
        case StorageIntegrityAction.discardCookiesAndRegenerateKey:
          // 書き込みに失敗した場合に何も消さないよう、鍵を先に書く
          encryptionKey = await _writeNewEncryptionKey(inspection);
          await _discardCookieStorage(directoryPath, decision.failure!);
          await _deleteEncryptedCacheBox(directoryPath);
          await _deleteEncryptedWebStorageBox(directoryPath);
      }

      final cookieBox = await _openCookieBox(
        directoryPath,
        encryptionKey,
        openedBoxes,
      );
      await _migrateLegacyCookieBoxIfNeeded(cookieBox);

      final queueOwner =
          await _loadPersistedQueueOwner(portPreferenceBox, encryptionKey);

      _hiveDirectoryPath = directoryPath;
      _storageEncryptionKey = encryptionKey;
      _keyStageGeneration = _storageGeneration;
      _cookieBox = cookieBox;
      _currentQueueOwner = queueOwner.owner;
      // 信頼できない記録は、起動時に一時停止へ変える（[start]）
      _queueOwnerRecordUntrusted = queueOwner.untrusted;
      return cookieBox;
    } catch (_) {
      await _closeBoxesQuietly(openedBoxes);
      if (!(_portPreferenceBox?.isOpen ?? false)) {
        _portPreferenceBox = null;
      }
      _cookieBox = null;
      _storageEncryptionKey = null;
      rethrow;
    }
  }

  /// Box を開き、この呼び出しで新たに開いた場合は [openedBoxes] に加えます。
  ///
  /// 失敗時に閉じるのは、この呼び出しで新たに開いた Box だけにします。
  /// 他の処理やインスタンスが開いている Box を閉じないためです。
  ///
  /// [name] Box の名前。
  /// [openedBoxes] 新たに開いた Box を記録する一覧。失敗時に閉じるために使います。
  /// [encryptionKey] 暗号化 Box の場合の鍵。平文の Box では `null`。
  ///
  /// Returns: 開いた Box。既に開いている場合はその Box。
  Future<Box> _openBoxTracked(
    String name,
    List<BoxBase> openedBoxes, {
    Uint8List? encryptionKey,
  }) async {
    final wasOpen = Hive.isBoxOpen(name);
    final box = await Hive.openBox(
      name,
      encryptionCipher:
          encryptionKey == null ? null : HiveAesCipher(encryptionKey),
    );
    if (!wasOpen) {
      openedBoxes.add(box);
    }
    return box;
  }

  /// Cookie の暗号化 Box を開きます。
  ///
  /// 鍵との照合を済ませた後に呼びます。それでも開けない場合や、開けても
  /// Cookie として読めない値がある場合は、途中の記録が壊れています
  /// （[_openIntactBox]）。開けないままでは起動できないため、先頭側が壊れた
  /// 場合と同じく [StorageIntegrityFailure.corrupted] として Cookie を破棄し、
  /// 作り直します。鍵と他の暗号化 Box はそのまま使います。
  ///
  /// 段階 1 の中で、初期化のロックを保持したまま呼びます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [encryptionKey] 照合済みの鍵。
  /// [openedBoxes] この呼び出しで開いた Box を加える一覧。
  ///
  /// Returns: 開いた Cookie の暗号化 Box。
  ///
  /// Throws:
  ///   * [FileSystemException] ファイルを開けない場合。
  ///   * [HiveError] 作り直した Box も開けない場合。
  Future<Box> _openCookieBox(
    String directoryPath,
    Uint8List encryptionKey,
    List<BoxBase> openedBoxes,
  ) async {
    try {
      return await _openIntactBox(
        _encryptedCookieBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
        isValidValue: _isStoredCookieRecord,
      );
    } on _CorruptedBoxException {
      await _deleteBoxAfterFailedOpen(_encryptedCookieBoxName, directoryPath);
      // 削除済みでも、破棄の記録（イベントと診断情報）は同じ経路で残す
      await _discardCookieStorage(
        directoryPath,
        StorageIntegrityFailure.corrupted,
      );
      return _openBoxTracked(
        _encryptedCookieBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
    }
  }

  /// 送信済みのべき等性キーを記録する Box を開きます。
  ///
  /// 開けない場合や、記録日時として読めない値がある場合は、途中の記録が
  /// 壊れています（[_openIntactBox]）。開けないままでは起動できないため、
  /// Box を作り直し、[ProxyEventType.errorOccurred]（phase は
  /// `idempotencyStoreRecovery`）で知らせます。作り直すと、保持期間内に届いた
  /// 記録が失われます。その間は同じキーの要求を送信済みとして止められず、
  /// 状態の照会も [RequestState.delivered] ではなく [RequestState.unknown] を
  /// 返します。
  ///
  /// 段階 2 の中で、初期化のロックを保持したまま呼びます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [openedBoxes] この呼び出しで開いた Box を加える一覧。
  ///
  /// Returns: 開いた Box。
  ///
  /// Throws:
  ///   * [FileSystemException] ファイルを開けない場合。
  ///   * [HiveError] 作り直した Box も開けない場合。
  Future<Box> _openIdempotencyBox(
    String directoryPath,
    List<BoxBase> openedBoxes,
  ) async {
    try {
      return await _openIntactBox(
        _idempotencyBoxName,
        openedBoxes,
        isValidValue: (value) => value is String,
      );
    } on _CorruptedBoxException catch (corruption) {
      await _deleteBoxAfterFailedOpen(_idempotencyBoxName, directoryPath);
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'idempotencyStoreRecovery',
        'error': corruption.cause.toString(),
      });
      return _openBoxTracked(_idempotencyBoxName, openedBoxes);
    }
  }

  /// [ProxyConfig.enableWebStorageInheritance] が `true` かどうかを返します。
  bool get _isWebStorageInheritanceEnabled =>
      _config?.enableWebStorageInheritance == true;

  /// WebStorage の写しを保存する暗号化 Box を開きます。
  ///
  /// [ProxyConfig.enableWebStorageInheritance] が `false` の場合は Box を
  /// 開かず、0.25.0 までの平文の Box（`proxy_web_storage`）をファイルごと
  /// 削除して `null` を返します（削除の失敗では起動を止めません。
  /// [_deleteLegacyWebStorageBox]）。暗号化 Box（`proxy_web_storage_secure`）は
  /// 消しません（[clearWebStorageSnapshot] で消せます）。
  ///
  /// `true` の場合は暗号化 Box を開き、平文の Box が残っていれば写しを移して
  /// から、平文の Box を空にして圧縮し、ファイルごと削除します
  /// （[_migrateLegacyWebStorageBox]）。暗号化 Box に写しがある場合は、
  /// そちらが新しいため平文の写しは移しません。暗号化 Box を開けない場合や
  /// 保存しない形の値がある場合は、写しは画面から作り直せるため、Box を
  /// 作り直して [ProxyEventType.errorOccurred]（`phase:
  /// webStorageRecovery`）で知らせ、作り直した Box へ同じく平文の写しを
  /// 移します。移行の失敗では起動を止めません。
  ///
  /// 段階 2 の中で、初期化のロックを保持したまま呼びます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [encryptionKey] 保存領域の暗号化鍵。
  /// [openedBoxes] この呼び出しで開いた Box を加える一覧。
  ///
  /// Returns: 開いた暗号化 Box。無効な場合は `null`。
  ///
  /// Throws:
  ///   * [FileSystemException] ファイルを開けない場合。
  ///   * [HiveError] 作り直した Box も開けない場合。
  Future<Box?> _openWebStorageBox(
    String directoryPath,
    Uint8List encryptionKey,
    List<BoxBase> openedBoxes,
  ) async {
    if (!_isWebStorageInheritanceEnabled) {
      // 以前に開いた Box が残っていれば閉じ、無効な間は書き込まない
      final previous = _webStorageBox;
      if (previous != null && previous.isOpen) {
        await previous.close();
      }
      await _deleteLegacyWebStorageBox(directoryPath);
      return null;
    }

    Box box;
    try {
      box = await _openIntactBox(
        _encryptedWebStorageBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
        isValidValue: (value) => value is Map,
      );
    } on _CorruptedBoxException catch (corruption) {
      await _deleteBoxAfterFailedOpen(
        _encryptedWebStorageBoxName,
        directoryPath,
      );
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'webStorageRecovery',
        'error': corruption.cause.runtimeType.toString(),
      });
      box = await _openBoxTracked(
        _encryptedWebStorageBoxName,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
    }

    // 作り直した場合も、平文の Box が残っていれば移す
    await _migrateLegacyWebStorageBox(directoryPath, box);
    return box;
  }

  /// 0.25.0 までの平文の WebStorage の Box から、暗号化 Box へ写しを移します。
  ///
  /// 平文の Box のファイルがある場合だけ開きます。移した後、平文の Box を
  /// 空にして圧縮し、ファイルごと削除します。削除はファイルを消すだけで、
  /// フラッシュ上の物理的な消去は保証しません。平文の Box を開けない場合
  /// （途中の記録が壊れている場合）は、移さずにファイルを削除します。
  ///
  /// 写しは画面から作り直せるため、移行に失敗しても起動は止めず、
  /// [ProxyEventType.errorOccurred]（`phase: webStorageMigration`、`error` は
  /// 例外の型名）で知らせて続けます。平文の Box は残るため、次の起動で
  /// 移し直します。開いた平文の Box は、失敗した場合も閉じます。例外は
  /// 送出しません。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [target] 移し先の暗号化 Box。
  Future<void> _migrateLegacyWebStorageBox(
    String directoryPath,
    Box target,
  ) async {
    if (findHiveBoxFile(directoryPath, _legacyWebStorageBoxName) == null ||
        Hive.isBoxOpen(_legacyWebStorageBoxName)) {
      // 別のインスタンスが開いている平文の Box は、そのインスタンスに任せる
      return;
    }

    Box? legacyBox;
    try {
      try {
        legacyBox = await Hive.openBox(
          _legacyWebStorageBoxName,
          path: directoryPath,
        );
      } on FileSystemException {
        rethrow;
      } catch (_) {
        // 途中の記録が壊れて開けない平文の Box は、移さずに削除する
        await _deleteBoxAfterFailedOpen(
          _legacyWebStorageBoxName,
          directoryPath,
        );
        return;
      }

      await _storageTestHooks?.beforeLegacyWebStorageMoved?.call();
      final legacySnapshot = legacyBox.get(_webStorageSnapshotKey);
      if (legacySnapshot is Map &&
          !target.containsKey(_webStorageSnapshotKey)) {
        await target.put(_webStorageSnapshotKey, legacySnapshot);
      }
      // ファイルを消す前に記録を消して圧縮し、写しのバイト列を残す期間を短くする
      await legacyBox.clear();
      await legacyBox.compact();
      await legacyBox.deleteFromDisk();
    } catch (error) {
      // 写しは画面から作り直せるため起動は止めない。平文の Box は残り、
      // 次の起動で移し直す
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'webStorageMigration',
        'error': error.runtimeType.toString(),
      });
    } finally {
      final opened = legacyBox;
      if (opened != null && opened.isOpen) {
        try {
          await opened.close();
        } catch (_) {
          // 閉じられなくても、次の起動で開き直して移す
        }
      }
    }
  }

  /// 0.25.0 までの平文の WebStorage の Box をファイルごと削除します。
  ///
  /// [ProxyConfig.enableWebStorageInheritance] が `false` の起動で呼びます。
  /// 別のインスタンスが開いている場合は、閉じずに空にして圧縮します。
  /// 削除に失敗しても起動は止めず、[ProxyEventType.errorOccurred]
  /// （`phase: webStorageMigration`、`error` は例外の型名）で知らせて続けます。
  /// Box は残るため、次の起動で削除し直します。例外は送出しません。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  Future<void> _deleteLegacyWebStorageBox(String directoryPath) async {
    try {
      await _storageTestHooks?.beforeLegacyWebStorageDeleted?.call();
      await _clearOrDeleteBox(_legacyWebStorageBoxName, directoryPath);
    } catch (error) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'webStorageMigration',
        'error': error.runtimeType.toString(),
      });
    }
  }

  /// Box を、開いていなければファイルごと削除し、開いていれば空にして
  /// 圧縮します。
  ///
  /// 開いている Box を [Hive.deleteBoxFromDisk] で消すと、開いている
  /// 他のインスタンスの Box まで閉じてしまうためです。
  ///
  /// [name] Box の名前。
  /// [directoryPath] Hive の保存先ディレクトリ。
  ///
  /// Throws:
  ///   * [FileSystemException] ファイルを削除できない場合。
  Future<void> _clearOrDeleteBox(String name, String directoryPath) async {
    if (Hive.isBoxOpen(name)) {
      final box = Hive.box(name);
      await box.clear();
      await box.compact();
      return;
    }
    if (findHiveBoxFile(directoryPath, name) == null) {
      return;
    }
    await Hive.deleteBoxFromDisk(name, path: directoryPath);
  }

  /// Box を開き、途中の記録が壊れていないかを確かめます。
  ///
  /// 0.21.0 以前の版は、UTF-8 で 255 バイトを超えるキーを、長さの欄を
  /// 桁あふれさせたまま書いていました（Hive は長さを 1 バイトに書き、
  /// リリースビルドでは拒否しないため）。CRC は正しいため Hive は破損として
  /// 切り詰めず、キーの続きを値として読みます。その結果は値の先頭の 1 バイトで
  /// 決まり、[HiveError] のほか [RangeError] などで開けないか、別の型の値として
  /// 開けてしまいます（暗号化 Box では復号した値の先頭が鍵ごとに変わるため、
  /// どちらも起こります）。そのため、ファイルを開けない場合
  /// （[FileSystemException]）を除くすべての失敗と、[isValidValue] を満たさない
  /// 値を破損として扱います。
  ///
  /// 既に開いていた Box は、開いたときに確かめているため確かめ直しません。
  /// 破損と判定した場合は、この呼び出しで開いた Box を閉じてから例外を送出します。
  ///
  /// [name] Box の名前。
  /// [openedBoxes] この呼び出しで開いた Box を加える一覧。
  /// [encryptionKey] 暗号化 Box の場合の鍵。平文の Box では `null`。
  /// [isValidValue] 保存した値として正しいかを判定する関数。
  ///
  /// Returns: 開いた Box。
  ///
  /// Throws:
  ///   * [_CorruptedBoxException] 途中の記録が壊れている場合。
  ///   * [FileSystemException] ファイルを開けない場合。
  Future<Box> _openIntactBox(
    String name,
    List<BoxBase> openedBoxes, {
    Uint8List? encryptionKey,
    required bool Function(Object? value) isValidValue,
  }) async {
    final wasOpen = Hive.isBoxOpen(name);
    final Box box;
    try {
      box = await _openBoxTracked(
        name,
        openedBoxes,
        encryptionKey: encryptionKey,
      );
    } on FileSystemException {
      rethrow;
    } catch (error) {
      throw _CorruptedBoxException(error);
    }

    if (wasOpen || box.values.every(isValidValue)) {
      return box;
    }

    openedBoxes.remove(box);
    await box.close();
    throw _CorruptedBoxException(
      StateError('Box $name holds a value that it never stores'),
    );
  }

  /// Cookie の暗号化 Box に保存した値として読めるかを返します。
  ///
  /// [value] Box から読んだ値。
  ///
  /// Returns: [CookieRecord] として読める場合は `true`。
  bool _isStoredCookieRecord(Object? value) {
    if (value is! Map) {
      return false;
    }
    try {
      CookieRecord.fromMap(value);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 開けなかった、または壊れていた Box のファイルを削除します。
  ///
  /// Hive は開けなかった Box を、完了を待たずに閉じます。閉じる処理は最後に
  /// ロックファイルを削除するため、それが消えるのを待ってから削除します。
  /// 待たずに作り直すと、古い閉じる処理が作り直した Box のロックファイルを
  /// 消してしまいます。また Windows では、閉じ終えるまでファイルを削除できません。
  /// 待つ時間と削除の試行には上限を設け、上限を超えた場合も削除を試みます。
  ///
  /// [name] Box の名前。
  /// [directoryPath] Hive の保存先ディレクトリ。
  ///
  /// Throws:
  ///   * [FileSystemException] 上限回数まで繰り返しても削除できない場合。
  Future<void> _deleteBoxAfterFailedOpen(
    String name,
    String directoryPath,
  ) async {
    final lockFile = File(
      '$directoryPath${Platform.pathSeparator}${name.toLowerCase()}.lock',
    );
    for (var attempt = 1;; attempt++) {
      final isLast = attempt >= _failedOpenDeleteAttempts;
      if (!isLast && await lockFile.exists()) {
        await Future<void>.delayed(_failedOpenDeleteRetryDelay);
        continue;
      }
      try {
        await Hive.deleteBoxFromDisk(name, path: directoryPath);
        return;
      } on FileSystemException {
        if (isLast) {
          rethrow;
        }
        await Future<void>.delayed(_failedOpenDeleteRetryDelay);
      }
    }
  }

  /// 応答キャッシュを、[ProxyConfig.encryptResponseCache] に従って開きます。
  ///
  /// 暗号化しない場合は、暗号化した記録が残っていても平文へ戻さずに削除します。
  /// 暗号化した内容を平文で書き出さないためで、キャッシュは空から始まります。
  /// 古い形式の記録や、暗号化する前の平文の記録は、開いた後に移します
  /// （[ResponseCacheStore.open]）。移行の失敗は
  /// [ProxyEventType.errorOccurred] で知らせ、起動は続けます。
  ///
  /// `start()` の後に裏で、[_cacheOpeningLock] を保持したまま呼びます。
  /// 移行は [_shouldStopCacheOpening] が `true` になると打ち切ります。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [encryptionKey] 暗号化 Box の鍵。
  /// [openedBoxes] この呼び出しで開いた Box を加える一覧。
  ///
  /// Returns: 開いた応答キャッシュ。
  Future<ResponseCacheStore> _openCacheStore(
    String directoryPath,
    Uint8List encryptionKey,
    List<BoxBase> openedBoxes,
  ) async {
    final encrypt = _config?.encryptResponseCache ?? true;
    if (!encrypt) {
      await _deleteEncryptedCacheBox(directoryPath);
    }

    return ResponseCacheStore.open(
      directoryPath: directoryPath,
      encrypt: encrypt,
      encryptionKey: encryptionKey,
      openedBoxes: openedBoxes,
      onMigrationError: (phase, error, {failedCount}) {
        _emitEvent(ProxyEventType.errorOccurred, '', {
          'phase': phase,
          if (failedCount != null) 'failedCount': failedCount,
          'error': error.toString(),
        });
      },
      beforeEntryMoved: _storageTestHooks?.beforeCacheEntryMoved,
      shouldStopMigration: () => _shouldStopCacheOpening,
    );
  }

  /// 暗号化した応答キャッシュの Box をファイルごと削除します。
  ///
  /// 開いている場合は Hive が閉じてから削除します。捨ててよいキャッシュの
  /// 削除に失敗しただけで起動を止めないよう、失敗は
  /// [ProxyEventType.errorOccurred]（`phase: cacheEncryptionCleanup`）で
  /// 知らせて続けます。残ったファイルは暗号化されており、鍵と合わなければ
  /// Hive が開くときに空にします。例外は送出しません。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  Future<void> _deleteEncryptedCacheBox(String directoryPath) async {
    try {
      await ResponseCacheStore.deleteEncrypted(directoryPath);
    } catch (error) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'cacheEncryptionCleanup',
        'error': error.toString(),
      });
    }
  }

  /// WebStorage の写しの暗号化 Box をファイルごと削除します。
  ///
  /// 鍵を作り直す場合と、復旧 API が鍵を削除する場合に呼びます。古い鍵で
  /// 暗号化した写しは読めないためです。写しは画面から作り直せるため、失敗は
  /// [ProxyEventType.errorOccurred]（`phase: webStorageEncryptionCleanup`）で
  /// 知らせて続けます。残ったファイルは暗号化されており、鍵と合わなければ
  /// Hive が開くときに空にします。例外は送出しません。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  Future<void> _deleteEncryptedWebStorageBox(String directoryPath) async {
    try {
      await Hive.deleteBoxFromDisk(
        _encryptedWebStorageBoxName,
        path: directoryPath,
      );
    } catch (error) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'webStorageEncryptionCleanup',
        'error': error.runtimeType.toString(),
      });
    }
  }

  /// 復旧 API が Box を照合し直すときの、Box ごとの時間の上限を返します。
  Duration get _recoveryVerificationTimeLimit =>
      _storageTestHooks?.recoveryVerificationTimeLimit ??
      _defaultRecoveryVerificationTimeLimit;

  /// 開いている Box のファイルの場所から、Hive の保存先ディレクトリを求めます。
  ///
  /// Hive の保存先は公開されておらず、アダプタ 0 が登録済みの場合は
  /// `initFlutter()` を呼ばないため、path_provider で求めた場所とずれ得ます。
  ///
  /// [box] 保存先にある、開いている Box。
  ///
  /// Returns: 保存先ディレクトリのパス。
  ///
  /// Throws:
  ///   * [StateError] Box のファイルの場所を取得できない場合。
  String _resolveHiveDirectoryPath(Box box) {
    final boxPath = box.path;
    if (boxPath == null) {
      throw StateError('Hive storage directory is not available');
    }
    return File(boxPath).parent.path;
  }

  /// 暗号化鍵を読み取るクラスを返します。
  EncryptionKeyReader get _encryptionKeyReader => EncryptionKeyReader(
        storage: _keyStorage,
        storageKey: _cookieEncryptionKeyStorageKey,
        rereadInterval:
            _storageTestHooks?.keyRereadInterval ?? _defaultKeyRereadInterval,
        rereadAttempts:
            _storageTestHooks?.keyRereadAttempts ?? _defaultKeyRereadAttempts,
      );

  /// 判定表で起動失敗となった場合の例外を組み立てます。
  ///
  /// [failure] 起動失敗の種別。
  /// [inspection] 暗号化 Box の照合結果。
  ///
  /// Returns: 種別と Box ごとの照合結果を持つ例外。
  StorageIntegrityException _buildStorageIntegrityException(
    StorageIntegrityFailure failure,
    StorageInspection inspection,
  ) {
    return StorageIntegrityException(
      'Encrypted storage cannot be used (${failure.name})',
      failure: failure,
      boxResults: Map.unmodifiable(inspection.results),
      error: inspection.keyRead.error,
    );
  }

  /// 新しい暗号化鍵を生成し、secure storage へ書き込みます。
  ///
  /// [inspection] 暗号化 Box の照合結果。書き込みに失敗した場合の例外に含めます。
  ///
  /// Returns: 書き込んだ鍵。
  ///
  /// Throws:
  ///   * [StorageIntegrityException] 書き込みに失敗した場合。
  Future<Uint8List> _writeNewEncryptionKey(StorageInspection inspection) async {
    final encryptionKey = _generateCookieEncryptionKey();
    try {
      await _keyStorage.write(
        _cookieEncryptionKeyStorageKey,
        base64Encode(encryptionKey),
      );
    } catch (error) {
      throw StorageIntegrityException(
        'Failed to write a new encryption key',
        failure: StorageIntegrityFailure.keyWriteFailed,
        boxResults: Map.unmodifiable(inspection.results),
        error: error,
      );
    }

    _encryptionKeyGeneratedStopwatch = Stopwatch()..start();
    // 別のインスタンスが古い鍵のまま段階 2 を進めないよう、保存領域の世代を進める
    _storageGeneration++;
    return encryptionKey;
  }

  /// 鍵と合わない Cookie の暗号化 Box を破棄し、イベントと診断情報で知らせます。
  ///
  /// イベントはブロードキャストのため、後から購読したアプリには届きません。
  /// 起動後は [getDiagnostics] で確認できます。
  ///
  /// [directoryPath] Hive の保存先ディレクトリ。
  /// [reason] 破棄する理由。
  Future<void> _discardCookieStorage(
    String directoryPath,
    StorageIntegrityFailure reason,
  ) async {
    await Hive.deleteBoxFromDisk(_encryptedCookieBoxName, path: directoryPath);
    _cookieBox = null;
    _lastCookieStorageDiscardedAt = DateTime.now();
    _lastCookieStorageDiscardReason = reason;
    _emitEvent(
      ProxyEventType.cookieStorageDiscarded,
      '',
      {'reason': reason.name},
    );
  }

  /// Cookie と業務データの暗号化に使う新しい AES-256 鍵を生成します。
  Uint8List _generateCookieEncryptionKey() {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(
        _cookieEncryptionKeyLength,
        (_) => random.nextInt(256),
        growable: false,
      ),
    );
  }

  /// 既存の平文 Cookie Box を暗号化 Box へ一度だけ移行します。
  ///
  /// 暗号化 Box に同じ Cookie が既にある場合は、新しいセッションを古い値で
  /// 上書きしないよう書き写しません。移行に失敗した場合は平文 Box を継続利用せず、
  /// 例外を送出します。
  ///
  /// [encryptedCookieBox] 書き写し先の暗号化 Cookie Box。
  ///
  /// Throws:
  ///   * [CookieOperationException] 旧平文 Cookie Box を読めない、書き写せない、
  ///     または削除できなかった場合。元の例外が [Exception] なら cause に持ちます。
  Future<void> _migrateLegacyCookieBoxIfNeeded(Box encryptedCookieBox) async {
    if (!await Hive.boxExists(_legacyCookieBoxName)) {
      return;
    }

    Box? legacyCookieBox;
    try {
      legacyCookieBox = Hive.isBoxOpen(_legacyCookieBoxName)
          ? Hive.box(_legacyCookieBoxName)
          : await Hive.openBox(_legacyCookieBoxName);

      final now = DateTime.now().toUtc();
      final cookieRecords = <CookieRecord>[];
      for (final key in legacyCookieBox.keys) {
        final data = legacyCookieBox.get(key) as Map?;
        if (data == null) {
          continue;
        }

        final cookieRecord = CookieRecord.fromMap(data);
        if (!cookieRecord.isExpiredAt(now)) {
          cookieRecords.add(cookieRecord);
        }
      }

      for (final cookieRecord in cookieRecords) {
        if (encryptedCookieBox.containsKey(cookieRecord.storageKey)) {
          continue;
        }
        await encryptedCookieBox.put(
          cookieRecord.storageKey,
          cookieRecord.toMap(),
        );
      }
    } catch (e) {
      throw CookieOperationException(
        'migrateLegacy',
        'Failed to migrate legacy cookie box: $e',
        e is Exception ? e : null,
      );
    } finally {
      if (legacyCookieBox != null && legacyCookieBox.isOpen) {
        await legacyCookieBox.close();
      }
    }

    try {
      await Hive.deleteBoxFromDisk(_legacyCookieBoxName);
    } catch (e) {
      throw CookieOperationException(
        'migrateLegacy',
        'Failed to delete legacy cookie box: $e',
        e is Exception ? e : null,
      );
    }
  }

  /// ネットワーク接続状態の監視を開始します。
  ///
  /// オンライン/オフラインの切り替わりを検知し、
  /// オンライン復帰時にキューの消化を自動実行します。
  void _startConnectivityMonitoring() {
    _hasReceivedConnectivityEvent = false;
    _connectivitySubscription =
        Connectivity().onConnectivityChanged.listen((dynamic results) {
      _hasReceivedConnectivityEvent = true;
      _onlineDecisionSource = OnlineDecisionSource.linkLayer;

      final wasOnline = _isOnline;
      _isOnline = _resolveOnlineState(results);

      if (wasOnline != _isOnline) {
        _emitEvent(
          _isOnline
              ? ProxyEventType.networkOnline
              : ProxyEventType.networkOffline,
          '',
          {'connectivity': results.toString()},
        );

        if (_isOnline) {
          // リンク層が復帰した直後は状況が変わっている可能性が高いため即確認する
          if (_upstreamCircuitState != UpstreamCircuitState.closed) {
            _scheduleUpstreamProbe(immediate: true);
          }

          _drainQueue();
        } else {
          // リンク層が切れている間の復帰確認は無駄なため止める
          _upstreamProbeTimer?.cancel();
          _upstreamProbeTimer = null;
        }
      }
    });
  }

  /// 起動時のオンライン状態を実際の接続状態で初期化します。
  ///
  /// `onConnectivityChanged` は状態が変化したときしか通知しないため、
  /// 機内モードや圏外で起動した場合に初期値のままオンラインと誤判定します。
  /// これを防ぐため、起動時の接続状態を取得して初期値を確定します。
  ///
  /// 取得に時間がかかっても起動を止めないよう待ち時間の上限を設け、
  /// 取得できない場合は従来どおりオンラインとみなして実リクエストの結果に委ねます。
  Future<void> _initializeOnlineState() async {
    try {
      final results = await Connectivity()
          .checkConnectivity()
          .timeout(_initialConnectivityTimeout);

      // 取得を待つ間に変化イベントを受信していた場合は、より新しいイベントを優先する
      if (_hasReceivedConnectivityEvent) {
        return;
      }

      _isOnline = _resolveOnlineState(results);
      _onlineDecisionSource = OnlineDecisionSource.initial;
    } catch (e) {
      // 取得に失敗した場合も、変化イベントを受信済みならそちらを優先する
      if (_hasReceivedConnectivityEvent) {
        return;
      }

      // 取得できない環境では安全側に倒し、オンラインのまま起動を継続する
      _isOnline = true;
      _onlineDecisionSource = OnlineDecisionSource.initial;
    }
  }

  /// 接続状態の通知内容からオンラインかどうかを判定します。
  ///
  /// [results] `connectivity_plus` から受け取った接続状態。
  /// プラグインのバージョンによって [ConnectivityResult] または
  /// `List<ConnectivityResult>` のどちらかで渡されるため両方を受け付けます。
  ///
  /// Returns: オンラインと判定した場合は `true`。
  bool _resolveOnlineState(dynamic results) {
    return switch (results) {
      List list when list.isNotEmpty =>
        !list.every((r) => r == ConnectivityResult.none),
      ConnectivityResult result => result != ConnectivityResult.none,
      _ => true, // 不明な型や空の通知はフォールバックでオンラインと見なす（安全側）
    };
  }

  /// 上流へリクエストを転送できる状態かを返します。
  ///
  /// リンク層が接続済みで、かつ上流到達性のサーキットブレーカが遮断状態で
  /// ないことを条件にします。復帰確認中（halfOpen）は確認用の要求だけを
  /// 上流へ送り、通常のリクエストは待たせずにフォールバックへ回します。
  bool get _isUpstreamReachable =>
      _isOnline && _upstreamCircuitState == UpstreamCircuitState.closed;

  /// 上流到達性の判定に数えるべき失敗かを返します。
  ///
  /// 同時接続数の空き待ちによる失敗は proxy 側の混雑が原因であり、
  /// 上流の状態を表さないため除外します。
  ///
  /// [error] 発生した例外。
  ///
  /// Returns: 上流到達性の判定に数える場合は `true`。
  bool _shouldCountUpstreamFailure(Object error) {
    return _isUpstreamUnreachableError(error) &&
        error is! _UpstreamSlotTimeoutException;
  }

  /// 上流へ到達できたことを記録します。
  ///
  /// 上流がステータス行を返した時点で到達可能とみなすため、4xx や 5xx でも
  /// 成功として扱います。遮断中だった場合は遮断を解除します。
  void _recordUpstreamSuccess() {
    _lastUpstreamSuccessAt = DateTime.now();
    _consecutiveUpstreamFailures = 0;

    if (_upstreamCircuitState != UpstreamCircuitState.closed) {
      _closeUpstreamCircuit();
    }
  }

  /// 上流へ到達できなかったことを記録します。
  ///
  /// 連続失敗が [ProxyConfig.upstreamFailureThreshold] に達した場合は
  /// 遮断状態へ遷移し、以降のリクエストを待たせずにフォールバックへ回します。
  void _recordUpstreamFailure() {
    _consecutiveUpstreamFailures++;

    final threshold = _config?.upstreamFailureThreshold ?? 0;
    if (threshold <= 0 ||
        _upstreamCircuitState != UpstreamCircuitState.closed) {
      return;
    }

    if (_consecutiveUpstreamFailures >= threshold) {
      _openUpstreamCircuit();
    }
  }

  /// 上流到達性のサーキットブレーカを遮断状態にします。
  void _openUpstreamCircuit() {
    _upstreamCircuitState = UpstreamCircuitState.open;
    _upstreamProbeAttempts = 0;

    _emitEvent(ProxyEventType.upstreamCircuitOpened, '', {
      'consecutiveFailures': _consecutiveUpstreamFailures,
      'lastSuccessAt': _lastUpstreamSuccessAt?.toIso8601String(),
    });

    _scheduleUpstreamProbe();
  }

  /// 上流到達性のサーキットブレーカを通常状態へ戻します。
  void _closeUpstreamCircuit() {
    _upstreamProbeTimer?.cancel();
    _upstreamProbeTimer = null;
    _upstreamProbeAttempts = 0;
    _upstreamCircuitState = UpstreamCircuitState.closed;

    _emitEvent(ProxyEventType.upstreamCircuitClosed, '', {
      'lastSuccessAt': _lastUpstreamSuccessAt?.toIso8601String(),
    });

    // 遮断中に保留していた更新系リクエストを送信する
    // ignore: discarded_futures
    _drainQueue();
  }

  /// 上流到達性のサーキットブレーカの状態を初期化します。
  void _resetUpstreamCircuit() {
    _lastUpstreamSuccessAt = null;
    _upstreamProbeTimer?.cancel();
    _upstreamProbeTimer = null;
    _upstreamProbeAttempts = 0;
    _consecutiveUpstreamFailures = 0;
    _upstreamCircuitState = UpstreamCircuitState.closed;
  }

  /// 次回の復帰確認を予約します。
  ///
  /// [immediate] を `true` にすると待機せずに確認します。リンク層が復帰した
  /// 直後など、状況が変わった可能性が高い場合に使います。
  void _scheduleUpstreamProbe({bool immediate = false}) {
    _upstreamProbeTimer?.cancel();
    _upstreamProbeTimer = null;

    if (!_isRunning || _upstreamCircuitState == UpstreamCircuitState.closed) {
      return;
    }

    // リンク層が切れている間は確認しても失敗するため、復帰イベントを待つ
    if (!_isOnline) {
      return;
    }

    final delay =
        immediate ? Duration.zero : Duration(seconds: _upstreamProbeDelay);
    _upstreamProbeTimer = Timer(delay, () {
      // ignore: discarded_futures
      _probeUpstream();
    });
  }

  /// 現在の試行回数に対応する復帰確認の待機秒数を返します。
  int get _upstreamProbeDelay {
    final backoff = _config?.upstreamProbeBackoffSeconds;
    if (backoff == null || backoff.isEmpty) {
      return _defaultUpstreamProbeBackoffSeconds.last;
    }

    final index = _upstreamProbeAttempts;
    return index < backoff.length ? backoff[index] : backoff.last;
  }

  /// 上流の復帰を確認し、到達できた場合は遮断を解除します。
  Future<void> _probeUpstream() async {
    // 実行中（halfOpen）に再度呼ばれた場合は、確認が二重に走らないようにする
    if (!_isRunning || _upstreamCircuitState != UpstreamCircuitState.open) {
      return;
    }

    _upstreamCircuitState = UpstreamCircuitState.halfOpen;
    final reachable = await _sendUpstreamProbe();

    if (!_isRunning) {
      return;
    }

    if (reachable) {
      _recordUpstreamSuccess();
      return;
    }

    _upstreamCircuitState = UpstreamCircuitState.open;
    _upstreamProbeAttempts++;
    _scheduleUpstreamProbe();
  }

  /// 上流へ確認用の軽量リクエストを送ります。
  ///
  /// 死んだ keep-alive 接続を再利用しないよう、確認専用のクライアントを使います。
  ///
  /// Returns: 上流が応答した場合は `true`。ステータスコードは問いません。
  Future<bool> _sendUpstreamProbe() async {
    final config = _config;
    if (config == null || config.origin.isEmpty) {
      return false;
    }

    final timeout = config.upstreamProbeTimeout;
    // 本文は読み捨てるだけだが、自動解凍は共有クライアントと同じ扱いにそろえる
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..autoUncompress = false;
    try {
      final uri = _buildUpstreamUriFromParts(path: config.upstreamProbePath);
      final request = await client
          .openUrl(config.upstreamProbeMethod, uri)
          .timeout(timeout);
      final response = await request.close().timeout(timeout);
      await response.drain<void>().timeout(timeout);
      return true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// HTTPリクエストルーティング用のRouterを作成します。
  ///
  /// 全てのHTTPメソッドとパスをキャッチし、
  /// _handleRequestメソッドに転送する設定を行います。
  ///
  /// Returns: 設定済みのRouterインスタンス。
  Router _createRouter() {
    final router = Router();

    // 稼働確認用のエンドポイント（GET / HEAD のみ、上流へは転送しない）
    router.add('GET', _healthCheckPath, _handleHealthCheck);
    router.add('HEAD', _healthCheckPath, _handleHealthCheck);

    // 状態通知用のエンドポイント（GET のみ、上流へは転送しない）
    final statusPath = _statusPath;
    if (statusPath.isNotEmpty) {
      router.add('GET', statusPath, _handleStatusRequest);
    }

    // 管理エンドポイントは既定で無効。有効時のみ登録する。
    if (_config?.enableAdminApi ?? false) {
      router.add(
          'GET', '$_adminPathPrefix/quarantine', _handleAdminQuarantineList);
      router.add('POST', '$_adminPathPrefix/quarantine/<id>/retry',
          _handleAdminQuarantineRetry);
      router.add('DELETE', '$_adminPathPrefix/quarantine/<id>',
          _handleAdminQuarantineDiscard);
    }

    // 全てのリクエストをプロキシするキャッチオールハンドラ
    router.all('/<path|.*>', _handleRequest);

    return router;
  }

  /// `Host` ヘッダを検査するミドルウェアを取得します。
  ///
  /// 別のサイトのページが DNS rebinding で自分のホスト名を loopback へ
  /// 向けると、そのページから proxy へ要求が届き、応答も読めます。これを
  /// 防ぐため、稼働確認を含む全ての要求について、`Host` ヘッダのホスト名が
  /// [_allowedHostNames]（大文字と小文字は区別しない）に含まれ、ポートが
  /// 稼働中のポートと一致することを確かめます。ポートを書かない `Host` は、
  /// 稼働中のポートが 80 の場合だけ受け付けます。要求行が絶対 URL の場合は、
  /// その URL のホストとポートも同じ規則で確かめます。`X-Forwarded-Host` か
  /// `X-Forwarded-Proto` を持つ要求は、値にかかわらず拒否します
  /// （[_isAllowedRequestHost]）。
  ///
  /// 外れた要求は `403`（`text/plain`、`Cache-Control: no-store`）で
  /// 拒否します。秘密値の検査、CORS、統計より外側で行うため、CORS ヘッダは
  /// 付けず、統計とイベントにも数えません。要求ログには出力します。
  /// 稼働中のポートは再バインドで変わるため、要求ごとに、その要求を受けた
  /// 接続のローカルポートを読みます（[_requestLocalPort]）。
  ///
  /// Returns: `Host` ヘッダの検査用ミドルウェア。
  shelf.Middleware get _hostValidationMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) {
        if (!_isAllowedRequestHost(request)) {
          return shelf.Response.forbidden(
            'host is not allowed',
            headers: {
              'Content-Type': 'text/plain; charset=utf-8',
              'Cache-Control': 'no-store',
            },
          );
        }
        return innerHandler(request);
      };
    };
  }

  /// 要求の宛先ホストが proxy 自身を指しているかどうかを返します。
  ///
  /// dart:io は、要求に `X-Forwarded-Host` か `X-Forwarded-Proto` があると、
  /// その値を `scheme://host` の位置へそのまま埋め込んで `requestedUri` を
  /// 組み立てます。値にパスや userinfo を含めると、`requestedUri` の
  /// パス・クエリ・userinfo まで書き換えられ、照合したパスと別のパスが
  /// 上流へ渡ります。WebView はこれらのヘッダを送らないため、値にかかわらず
  /// 拒否します。
  ///
  /// [request] 判定する要求。
  ///
  /// Returns: `X-Forwarded-Host` と `X-Forwarded-Proto` を持たず、`Host`
  /// ヘッダがちょうど 1 つで、そのホスト名とポート、および要求の URL の
  /// scheme（`http`）、userinfo（なし）、ホストとポートが proxy 自身を指す
  /// 場合は `true`。
  bool _isAllowedRequestHost(shelf.Request request) {
    if (request.headers.containsKey('x-forwarded-host') ||
        request.headers.containsKey('x-forwarded-proto')) {
      return false;
    }

    final hostValues = request.headersAll['host'];
    if (hostValues == null || hostValues.length != 1) {
      return false;
    }
    final activePort = _requestLocalPort(request);
    final hostHeader = parseHostHeader(hostValues.single);
    if (hostHeader == null ||
        !_isAllowedHostAndPort(hostHeader.name, hostHeader.port, activePort)) {
      return false;
    }

    // 要求行が絶対 URL の場合、dart:io は Host ヘッダではなくその URL から
    // requestedUri を組み立てるため、そちらも確かめる
    final requestedUri = request.requestedUri;
    final requestedHost = requestedUri.host.toLowerCase();
    return requestedUri.scheme == 'http' &&
        requestedUri.userInfo.isEmpty &&
        _isAllowedHostAndPort(
          requestedHost.contains(':') ? '[$requestedHost]' : requestedHost,
          requestedUri.hasPort ? requestedUri.port : null,
          activePort,
        );
  }

  /// 要求を受けた接続のローカルポートを返します。
  ///
  /// 起動や再バインドでは、待ち受けを始めてから [_boundPort] を書き換える
  /// までの間にも要求が届くため、接続の情報を優先します。
  ///
  /// [request] 対象の要求。
  ///
  /// Returns: 接続のローカルポート。接続の情報が無い場合は稼働中のポート
  /// （[_activeProxyPort]）。稼働していない場合は `null`。
  int? _requestLocalPort(shelf.Request request) {
    final connectionInfo = request.context['shelf.io.connection_info'];
    if (connectionInfo is HttpConnectionInfo) {
      return connectionInfo.localPort;
    }
    return _activeProxyPort;
  }

  /// ホスト名とポートが稼働中の proxy を指しているかどうかを返します。
  ///
  /// [name] 小文字にそろえたホスト名。IPv6 アドレスは角括弧で囲んだ形。
  /// [port] ポート。書かれていない場合は `null`。
  /// [activePort] 要求を受けたポート（[_requestLocalPort]）。
  ///
  /// Returns: [name] が [_allowedHostNames] に含まれ、[port] が
  /// [activePort] と一致する場合（[port] が `null` なら [activePort] が 80
  /// の場合）は `true`。[activePort] が `null` の場合は `false`。
  bool _isAllowedHostAndPort(String name, int? port, int? activePort) {
    if (activePort == null || !_allowedHostNames.contains(name)) {
      return false;
    }
    return (port ?? 80) == activePort;
  }

  /// 符号化で隠した `.` と `..` のセグメントを含む要求を拒否する
  /// ミドルウェアを取得します。
  ///
  /// dart:io が解決しないまま届く `..%2F` や `%5C..` などは、上流のサーバが
  /// 復号してから解決すると、proxy が照合したパス（内部エンドポイント、
  /// キューへ入れない規則、ログインのパスなど）とは別の資源を指します。
  /// このため、[findRequestPathRejection] が理由を返した要求は、ルーターや
  /// 上流への転送より前に `400`（`text/plain`、`Cache-Control: no-store`）で
  /// 拒否し、[ProxyEventType.errorOccurred]（`phase: requestPath`、
  /// `reason`、`method`）で知らせます。
  ///
  /// 秘密値の検査（[_accessTokenMiddleware]）の後に行います。秘密値を
  /// 持たない要求は、パスによらずその検査が `403` で断り、イベントも
  /// 出さないため、端末内の別アプリがこのイベントを大量に出させることは
  /// できません。
  ///
  /// Returns: パスの検査用ミドルウェア。
  shelf.Middleware get _requestPathValidationMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) {
        final rejection = findRequestPathRejection(request.requestedUri.path);
        if (rejection == null) {
          return innerHandler(request);
        }

        _emitEvent(
          ProxyEventType.errorOccurred,
          request.requestedUri.toString(),
          {
            'phase': 'requestPath',
            'reason': rejection.name,
            'method': request.method,
          },
        );
        return shelf.Response.badRequest(
          body: 'request path is not allowed',
          headers: {
            'Content-Type': 'text/plain; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      };
    };
  }

  /// 秘密値を検査し、取り除いてから後段へ渡すミドルウェアを取得します。
  ///
  /// [ProxyConfig.requireAccessToken] が有効な場合、稼働確認を除き、
  /// [accessTokenCookieName] の Cookie または [accessTokenHeaderName] の
  /// ヘッダに [accessToken] を持たない要求を `403` で拒否します。設定に
  /// かかわらず、秘密値は後段へ渡す前に取り除き、上流への転送やキューへの
  /// 保存に含めません。また、WebView に置いた秘密値の Cookie を上書き
  /// されないよう、応答の `Set-Cookie` から予約名の Cookie を取り除きます。
  ///
  /// `Host` ヘッダの検査の後、パスの検査（[_requestPathValidationMiddleware]）
  /// の前に行います。
  ///
  /// Returns: 秘密値の検査用ミドルウェア。
  shelf.Middleware get _accessTokenMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        // 稼働確認は情報を返さず、probe() や外部の死活監視から使うため検査しない
        if ((_config?.requireAccessToken ?? true) &&
            !_isHealthCheckRequest(request) &&
            !_hasValidAccessToken(request)) {
          return shelf.Response.forbidden(
            'access token is required',
            headers: {
              'Content-Type': 'text/plain; charset=utf-8',
              'Cache-Control': 'no-store',
            },
          );
        }

        final response = await innerHandler(_stripAccessToken(request));
        return _stripAccessTokenSetCookie(response);
      };
    };
  }

  /// 応答の `Set-Cookie` から、秘密値と同じ名前の Cookie を取り除きます。
  ///
  /// [response] 後段が返した応答。
  ///
  /// Returns: 予約名の Cookie を取り除いた応答。含まない場合は [response]
  /// そのもの。
  shelf.Response _stripAccessTokenSetCookie(shelf.Response response) {
    for (final entry in response.headersAll.entries) {
      if (entry.key.toLowerCase() != 'set-cookie') {
        continue;
      }

      // 1 件の値に `, ` で連結した Cookie が含まれていても判定できるよう、
      // Cookie ごとに分けてから判定し、残りを同じ形式で連結し直す
      var removed = false;
      final remainingValues = <String>[];
      for (final value in entry.value) {
        final cookies = value.split(_joinedSetCookieSeparator);
        final remainingCookies = cookies
            .where((cookie) => _setCookieName(cookie) != accessTokenCookieName)
            .toList(growable: false);
        if (remainingCookies.length != cookies.length) {
          removed = true;
        }
        if (remainingCookies.isNotEmpty) {
          remainingValues.add(remainingCookies.join(', '));
        }
      }

      if (!removed) {
        return response;
      }
      return response.change(headers: {
        entry.key: remainingValues.isEmpty ? null : remainingValues,
      });
    }

    return response;
  }

  /// `Set-Cookie` ヘッダ値から Cookie 名を取り出します。
  ///
  /// [setCookie] `Set-Cookie` ヘッダ値の 1 件。
  ///
  /// Returns: 前後の空白を除いた Cookie 名。
  String _setCookieName(String setCookie) {
    final pair = setCookie.split(';').first;
    final separatorIndex = pair.indexOf('=');
    return (separatorIndex < 0 ? pair : pair.substring(0, separatorIndex))
        .trim();
  }

  /// 起動ごとの秘密値を生成します。
  ///
  /// Returns: 暗号論的乱数 32 バイトを base64url（パディングなし）にした値。
  String _generateAccessToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// 要求が正しい秘密値を持つかどうかを返します。
  ///
  /// 同じ名前の Cookie が複数ある場合は、いずれかが一致すれば許可します。
  ///
  /// [request] 判定する要求。
  ///
  /// Returns: Cookie またはヘッダの値が [accessToken] と一致する場合は `true`。
  bool _hasValidAccessToken(shelf.Request request) {
    final expected = _accessToken;
    if (expected == null) {
      return false;
    }

    final headerValues =
        request.headersAll[accessTokenHeaderName.toLowerCase()] ?? const [];
    for (final value in headerValues) {
      if (_constantTimeEquals(value.trim(), expected)) {
        return true;
      }
    }

    final cookieHeaders = request.headersAll['cookie'] ?? const [];
    for (final cookieHeader in cookieHeaders) {
      for (final cookie in _parseCookieHeaderPairs(cookieHeader)) {
        if (cookie.key == accessTokenCookieName &&
            _constantTimeEquals(cookie.value, expected)) {
          return true;
        }
      }
    }

    return false;
  }

  /// 2 つの文字列を、一致する位置に処理時間が左右されない方法で比較します。
  ///
  /// 長さが異なる場合は直ちに `false` を返します。秘密値は長さが固定のため、
  /// 長さから値は推測できません。
  ///
  /// [actual] 要求から受け取った値。
  /// [expected] 正しい値。
  ///
  /// Returns: 一致する場合は `true`。
  bool _constantTimeEquals(String actual, String expected) {
    final actualBytes = utf8.encode(actual);
    final expectedBytes = utf8.encode(expected);
    if (actualBytes.length != expectedBytes.length) {
      return false;
    }

    var difference = 0;
    for (var i = 0; i < expectedBytes.length; i++) {
      difference |= actualBytes[i] ^ expectedBytes[i];
    }
    return difference == 0;
  }

  /// 秘密値の Cookie とヘッダを取り除いた要求を返します。
  ///
  /// 上流へ秘密値を漏らさず、上流の Cookie とも混ぜないために使います。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 秘密値を取り除いた要求。含まない場合は [request] そのもの。
  shelf.Request _stripAccessToken(shelf.Request request) {
    // shelf はヘッダを大小文字を区別する Map へ写してから削除するため、
    // 実際に格納されているキー名のまま指定する
    final changedHeaders = <String, Object?>{};
    final headerName = accessTokenHeaderName.toLowerCase();
    for (final entry in request.headersAll.entries) {
      final lowerKey = entry.key.toLowerCase();
      if (lowerKey == headerName) {
        changedHeaders[entry.key] = null;
      } else if (lowerKey == 'cookie') {
        final remainingCookie = _removeAccessTokenCookie(entry.value);
        if (remainingCookie != null) {
          changedHeaders[entry.key] =
              remainingCookie.isEmpty ? null : remainingCookie;
        }
      }
    }

    if (changedHeaders.isEmpty) {
      return request;
    }
    return request.change(headers: changedHeaders);
  }

  /// `Cookie` ヘッダ値から秘密値の Cookie を取り除きます。
  ///
  /// [cookieHeaders] `Cookie` ヘッダ値の一覧。
  ///
  /// Returns: 取り除いた後の `Cookie` ヘッダ値（残りが無い場合は空文字列）。
  /// 秘密値の Cookie を含まない場合は `null`。
  String? _removeAccessTokenCookie(List<String> cookieHeaders) {
    var removed = false;
    final remainingSegments = <String>[];
    for (final cookieHeader in cookieHeaders) {
      for (final segment in cookieHeader.split(';')) {
        final trimmedSegment = segment.trim();
        if (trimmedSegment.isEmpty) {
          continue;
        }
        final separatorIndex = trimmedSegment.indexOf('=');
        final name = separatorIndex < 0
            ? trimmedSegment
            : trimmedSegment.substring(0, separatorIndex).trim();
        if (name == accessTokenCookieName) {
          removed = true;
          continue;
        }
        remainingSegments.add(trimmedSegment);
      }
    }

    return removed ? remainingSegments.join('; ') : null;
  }

  /// CORSヘッダを追加するミドルウェアを取得します。
  ///
  /// [ProxyConfig.addCorsHeaders] が有効な場合だけ、内部エンドポイントを
  /// 除くレスポンスへ CORS ヘッダを追加します。要求の `Origin` が
  /// [ProxyConfig.corsAllowedOrigins] のいずれかと一致した場合に限り、
  /// その値を `Access-Control-Allow-Origin` に返します。応答が `Origin` に
  /// よって変わるため、一致しない要求への応答にも `Vary: Origin` を付けます。
  /// `'*'` 指定時だけ、全ての要求へ `Access-Control-Allow-Origin: *` を
  /// 返します。`Access-Control-Allow-Credentials` は付けません。
  ///
  /// 秘密値の検査（[_accessTokenMiddleware]）はこのミドルウェアより外側で
  /// 行うため、秘密値を持たない要求（Cookie を送らない preflight を含む）
  /// への `403` には CORS ヘッダを付けません。
  ///
  /// Returns: CORSヘッダ追加用ミドルウェア。
  shelf.Middleware get _corsMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        final response = await innerHandler(request);

        // 内部エンドポイントは同一 origin 限定のため、他の origin へ開かない
        if (_isInternalEndpointRequest(request)) {
          return response;
        }

        // WebView のページは proxy と同一 origin のため、CORS ヘッダを必要としない
        if (!(_config?.addCorsHeaders ?? false)) {
          return response;
        }

        final String allowOrigin;
        if (_corsAllowsAnyOrigin) {
          allowOrigin = '*';
        } else {
          final requestOrigin = request.headers['origin'];
          if (requestOrigin == null || !_isCorsAllowedOrigin(requestOrigin)) {
            // 許可しない origin への応答でも、共有キャッシュが許可 origin 向けの
            // 応答と取り違えないよう Vary だけは付ける
            return response.change(headers: _varyOriginHeader(response));
          }
          allowOrigin = requestOrigin;
        }

        // 上流が返した同名のヘッダを優先する。既存のヘッダを展開して渡すと
        // 複数行の Set-Cookie が 1 行へ連結されるため、足りないものだけ渡す
        final corsHeaders = {
          'Access-Control-Allow-Origin': allowOrigin,
          'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
          'Access-Control-Allow-Headers':
              'Origin, Content-Type, Accept, Authorization',
        };
        return response.change(headers: {
          for (final entry in corsHeaders.entries)
            if (!response.headers.containsKey(entry.key))
              entry.key: entry.value,
          if (!_corsAllowsAnyOrigin) ..._varyOriginHeader(response),
        });
      };
    };
  }

  /// 要求の `Origin` が [ProxyConfig.corsAllowedOrigins] に含まれるかを
  /// 返します。
  ///
  /// [requestOrigin] 要求の `Origin` ヘッダの値。
  ///
  /// Returns: scheme、host、実効ポートが一覧のいずれかと一致する場合は
  /// `true`。origin として解釈できない値（不透明な origin を表す文字列
  /// `"null"` など）は `false`。
  bool _isCorsAllowedOrigin(String requestOrigin) {
    if (_corsAllowedOrigins.isEmpty) {
      return false;
    }
    final normalizedOrigin = _tryNormalizeMirroredOrigin(requestOrigin);
    return normalizedOrigin != null &&
        _corsAllowedOrigins.contains(normalizedOrigin);
  }

  /// 応答の `Vary` に `Origin` を加えるための変更用ヘッダを返します。
  ///
  /// [response] 後段が返した応答。
  ///
  /// Returns: 加えた後の `Vary` ヘッダ 1 件だけを持つマップ。既に `Origin`
  /// （または `*`）を含む場合は空のマップ。
  Map<String, String> _varyOriginHeader(shelf.Response response) {
    final currentVary = response.headers['vary'];
    if (currentVary == null || currentVary.trim().isEmpty) {
      return const {'Vary': 'Origin'};
    }

    final varyFields =
        currentVary.split(',').map((field) => field.trim().toLowerCase());
    if (varyFields.contains('origin') || varyFields.contains('*')) {
      return const {};
    }
    return {'Vary': '$currentVary, Origin'};
  }

  /// パス先頭の `/` の重複を 1 つにまとめるミドルウェアを取得します。
  ///
  /// shelf_router は `//x` を `/x` と別のパスとして照合する一方、転送や
  /// 中継などの処理は先頭の `/` を 1 つ落として `/x` と同じものとして扱う。
  /// この食い違いで、`//__offline_web_proxy/...` の内部エンドポイント宛ての
  /// 要求が上流へ転送されないよう、ルーターより前でパスをそろえる。
  ///
  /// Returns: パスを正規化するミドルウェア。
  shelf.Middleware get _leadingSlashNormalizationMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) {
        return innerHandler(_collapseLeadingSlashes(request));
      };
    };
  }

  /// パス先頭の `/` の重複を 1 つにまとめた要求を返します。
  ///
  /// 作り直した要求は hijack（`onHijack`）を引き継ぎません。proxy は
  /// hijack を使わないためです。WebSocket などで使う場合は中継が必要です。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 先頭の `/` が重複していない場合は [request] そのもの。
  /// 重複している場合は、パスだけを変えた新しい要求。
  shelf.Request _collapseLeadingSlashes(shelf.Request request) {
    final path = request.requestedUri.path;
    if (!path.startsWith('//')) {
      return request;
    }

    final collapsedPath = '/${path.replaceFirst(RegExp(r'^/+'), '')}';
    return shelf.Request(
      request.method,
      request.requestedUri.replace(path: collapsedPath),
      protocolVersion: request.protocolVersion,
      headers: request.headersAll,
      body: request.read(),
      context: request.context,
    );
  }

  /// グローバル例外ハンドリングミドルウェア
  ///
  /// ハンドラ内で未捕捉の例外が発生しても、コネクションを切断せずに
  /// 500レスポンスを返すことでクライアント側の `Connection closed before full header` を防ぎます。
  shelf.Middleware get _errorHandlingMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        try {
          return await innerHandler(request);
        } catch (e) {
          return shelf.Response.internalServerError(
            body: 'Internal server error',
            headers: {
              'Content-Type': 'text/plain; charset=utf-8',
              // 再利用された接続で不完全なヘッダが見えるのを防ぐため
              // 接続を確実に閉じる。
              'Connection': 'close',
            },
          );
        }
      };
    };
  }

  /// リクエスト統計情報を収集するミドルウェアを取得します。
  ///
  /// 各リクエストの受信時に統計カウンタを更新し、
  /// イベントを発生させます。
  ///
  /// Returns: 統計情報収集用ミドルウェア。
  shelf.Middleware get _statisticsMiddleware {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        // proxy 内部のエンドポイントは統計にもイベントにも含めない
        if (_isInternalEndpointRequest(request)) {
          return innerHandler(request);
        }

        _totalRequests++;

        final proxyRequestUrl = request.requestedUri.toString();
        final resolution = _resolveNavigationTargetInternal(
          targetUrl: proxyRequestUrl,
        );

        _emitEvent(ProxyEventType.requestReceived, request.url.toString(), {
          'method': request.method,
          'userAgent': request.headers['user-agent'],
          'proxyRequestUrl': _eventUrl(proxyRequestUrl),
          'resolvedUpstreamUrl':
              _eventUrlOrNull(resolution.upstreamUri?.toString()),
          'resolvedProxyUrl': _eventUrlOrNull(resolution.proxyUri?.toString()),
          'navigationDisposition': resolution.disposition.name,
          'navigationReason': resolution.reason.name,
          'usedLoopbackAlias': resolution.usedLoopbackAlias,
          'usedSourceUrl': resolution.usedSourceUrl,
          'isStaticResource': resolution.isStaticResource,
        });

        return await innerHandler(request);
      };
    };
  }

  /// HTTPリクエストを処理します。
  ///
  /// 静的リソース、オンライン/オフライン状態に応じて
  /// 適切なハンドラに振り分けます。
  ///
  /// [request] 処理するHTTPリクエスト。
  ///
  /// Returns: HTTPレスポンス。
  Future<shelf.Response> _handleRequest(shelf.Request request) async {
    final path = request.url.path.startsWith('/')
        ? request.url.path
        : '/${request.url.path}';

    // 無効な間も上流へ転送しない（[_handleWebStorageBridgeRequest] が 404 を返す）
    if (_isWebStorageBridgePath(path)) {
      return await _handleWebStorageBridgeRequest(request);
    }

    if (_isMirroredOriginPath(path)) {
      // 中継できない要求を設定済み origin へ回さない
      final rejection = _findMirroredOriginRejection(request, path);
      if (rejection != null) {
        return rejection;
      }
    } else if (_isStaticResourceServableMethod(request.method) &&
        await _isStaticResource(path)) {
      // 起動時に構築した静的リソース一覧を先に確認する。
      // GET と HEAD 以外は同名パスでも上流の処理が必要なため対象にしない。
      final staticResponse = await _serveStaticResource(request, path);
      if (staticResponse != null) {
        return staticResponse;
      }
      // 一覧にあってもアセットを読めない場合は 404 を返さず上流へ委ねる
    }

    // 接続状態と上流到達性に基づいて処理する。
    // 本文が上限を超えた要求は、転送もキュー保存もせず、オンラインでも
    // オフラインでも 413 を返す
    final shelf.Response response;
    try {
      response = _isUpstreamReachable
          ? await _handleOnlineRequest(request)
          : await _handleOfflineRequest(request);
    } on _RequestBodyTooLargeException {
      return _buildPayloadTooLargeResponse();
    }

    // オンラインとオフラインのどちらの経路でも同じ書き換えを通す
    return await _decorateResponseForMirroredOrigins(
      request: request,
      response: response,
    );
  }

  /// ミラー中継の要求を受け付けられない理由を判定します。
  ///
  /// [request] 受信した要求。
  /// [path] 先頭を `/` に正規化したリクエストパス。
  ///
  /// Returns: 受け付けられない場合に返す応答。受け付ける場合は `null`。
  shelf.Response? _findMirroredOriginRejection(
    shelf.Request request,
    String path,
  ) {
    if (!_isStaticResourceServableMethod(request.method)) {
      // 別 origin は資源の配信だけを想定しており、更新系はキューにも載せない
      _emitEvent(ProxyEventType.errorOccurred, request.url.toString(), {
        'phase': 'mirroredOrigin',
        'error': 'method is not allowed',
        'method': request.method,
      });
      return shelf.Response(
        HttpStatus.methodNotAllowed,
        headers: {
          'Allow': 'GET, HEAD',
          'Cache-Control': 'no-store',
        },
      );
    }

    final upstreamUri = _tryResolveMirroredUpstreamUri(
      path: path,
      query: request.url.query,
    );
    if (upstreamUri == null) {
      // 許可していない origin への中継は、設定の誤りとして追跡できるようにする
      _emitEvent(ProxyEventType.errorOccurred, request.url.toString(), {
        'phase': 'mirroredOrigin',
        'error': 'origin is not allowed',
      });
      return shelf.Response(
        HttpStatus.notFound,
        headers: {'Cache-Control': 'no-store'},
      );
    }

    return null;
  }

  /// WebStorage の写しを受け渡す内部エンドポイント宛ての要求かを返します。
  ///
  /// [ProxyConfig.enableWebStorageInheritance] によらず判定します。無効な
  /// 間も上流へ転送しないためです。
  ///
  /// [path] 先頭を `/` に正規化したリクエストパス。
  ///
  /// Returns: `/__offline_web_proxy/web_storage` か、その下のパスの場合は
  ///   `true`。
  bool _isWebStorageBridgePath(String path) {
    return path == _webStorageBridgePath ||
        path.startsWith('$_webStorageBridgePath/');
  }

  /// WebStorage 継承用のブリッジリクエストを処理します。
  ///
  /// 写しには画面の localStorage などが入るため、proxy 自身の origin の
  /// ページからの要求だけを受け付けます（[_isAllowedWebStorageBridgeRequest]）。
  /// 無効な場合はどのメソッドも `404` を返し、上流へは転送しません。
  /// `GET` と `POST` 以外は `405`（`Allow: GET, POST`）です。応答には
  /// すべて `Cache-Control: no-store` を付けます。本文の上限は
  /// [ProxyConfig.maxRequestBodyBytes] と 5 MiB の小さい方で、超えると `413`
  /// です。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: 受け渡しの応答。
  Future<shelf.Response> _handleWebStorageBridgeRequest(
    shelf.Request request,
  ) async {
    const noStore = {'Cache-Control': 'no-store'};
    if (!_isWebStorageInheritanceEnabled) {
      return shelf.Response.notFound('Not Found', headers: noStore);
    }

    final method = request.method.toUpperCase();
    if (method != 'GET' && method != 'POST') {
      return shelf.Response(
        HttpStatus.methodNotAllowed,
        body: 'method is not allowed',
        headers: {...noStore, 'Allow': 'GET, POST'},
      );
    }

    if (!_isAllowedWebStorageBridgeRequest(request, method)) {
      return shelf.Response.forbidden(
        'web storage bridge is not allowed',
        headers: noStore,
      );
    }

    if (method == 'POST') {
      // 写しは端末に保存するため、本文の上限を 5 MiB までに抑える
      final configuredLimit =
          _config?.maxRequestBodyBytes ?? _defaultMaxRequestBodyBytes;
      final Uint8List body;
      try {
        body = await _readRequestBodyBytes(
          request,
          maxBytes: min(configuredLimit, _maxWebStorageBodyBytes),
        );
      } on _RequestBodyTooLargeException {
        return _buildPayloadTooLargeResponse();
      }
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map) {
          await _persistWebStorageSnapshot(
            Map<String, dynamic>.from(decoded),
          );
        }
      } catch (_) {
        // 読めない本文は保存せず、何もしなかったものとして扱う
      }
      return shelf.Response.ok('ok', headers: noStore);
    }

    try {
      final snapshot = await _loadWebStorageSnapshot();
      return shelf.Response.ok(
        jsonEncode(snapshot),
        headers: {
          ...noStore,
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    } catch (_) {
      return shelf.Response.internalServerError(
        body: 'bridge failed',
        headers: noStore,
      );
    }
  }

  /// WebStorage bridge の要求が proxy 自身の origin のページから来ているかを
  /// 確認します。
  ///
  /// 比べる相手は設定済みの上流の origin ではなく proxy 自身の origin です
  /// （[_isProxyOwnOrigin]）。
  ///
  /// * `Sec-Fetch-Site` があり、`same-origin` と `none` 以外の場合は拒否します。
  /// * `POST` は `Origin` が必須です。
  /// * `GET` は `Origin` が無ければ受け付けます（同一 origin の `GET` の
  ///   `fetch` は `Origin` を送らないため）。
  /// * `Origin` がある場合は、proxy 自身の origin と一致する場合だけ受け付けます。
  ///
  /// [request] 受信した要求。
  /// [method] 大文字にそろえたメソッド（`GET` か `POST`）。
  ///
  /// Returns: 受け付ける場合は `true`。
  bool _isAllowedWebStorageBridgeRequest(
    shelf.Request request,
    String method,
  ) {
    final fetchSite = request.headers['sec-fetch-site']?.trim().toLowerCase();
    if (fetchSite != null &&
        fetchSite != 'same-origin' &&
        fetchSite != 'none') {
      return false;
    }

    final origin = request.headers['origin']?.trim();
    if (origin == null || origin.isEmpty) {
      return method == 'GET';
    }
    return _isProxyOwnOrigin(origin, _requestLocalPort(request));
  }

  /// `Origin` の値が proxy 自身の origin かどうかを返します。
  ///
  /// scheme が `http`、ポートが要求を受けたポート、ホストが `Host` ヘッダの
  /// 検査（[_hostValidationMiddleware]）で受け付けるホスト名
  /// （[_allowedHostNames]。`127.0.0.1` と `localhost` を含みます）の
  /// いずれかの場合に一致とみなします。パスなどを含む値と、`null` のような
  /// 不透明な origin は一致しません。
  ///
  /// [origin] `Origin` ヘッダの値。
  /// [activePort] 要求を受けたポート（[_requestLocalPort]）。
  ///
  /// Returns: proxy 自身の origin の場合は `true`。
  bool _isProxyOwnOrigin(String origin, int? activePort) {
    final uri = Uri.tryParse(origin);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return false;
    }
    final host = uri.host.toLowerCase();
    final name = host.contains(':') ? '[$host]' : host;
    return _isAllowedHostAndPort(
      name,
      uri.hasPort ? uri.port : null,
      activePort,
    );
  }

  /// WebStorage スナップショットを永続化します。
  ///
  /// [snapshot] 画面から受け取った写し。
  Future<void> _persistWebStorageSnapshot(Map<String, dynamic> snapshot) async {
    final box = _webStorageBox;
    if (box == null || !box.isOpen) {
      return;
    }

    await box.put(_webStorageSnapshotKey, snapshot);
  }

  /// WebStorage スナップショットを読み込みます。
  ///
  /// Returns: 保存した写し。無い場合は空の Map。
  Future<Map<String, dynamic>> _loadWebStorageSnapshot() async {
    final box = _webStorageBox;
    if (box == null || !box.isOpen) {
      return {};
    }

    final saved = box.get(_webStorageSnapshotKey);
    if (saved is Map) {
      return Map<String, dynamic>.from(saved);
    }
    return {};
  }

  /// 指定したパスが静的リソースかどうかを判定します。
  ///
  /// 起動時に構築した静的リソース一覧に一致するかどうかを返します。
  ///
  /// [path] チェックするパス。
  ///
  /// Returns: 静的リソースの場合は `true`。
  Future<bool> _isStaticResource(String path) async {
    return _isIndexedStaticResourcePath(path);
  }

  /// 静的リソースとして配信できるメソッドかどうかを返します。
  ///
  /// [method] 判定するHTTPメソッド。
  ///
  /// Returns: `GET` または `HEAD` の場合は `true`。
  bool _isStaticResourceServableMethod(String method) {
    final normalizedMethod = method.toUpperCase();
    return normalizedMethod == 'GET' || normalizedMethod == 'HEAD';
  }

  /// 同梱アセットを静的リソースとして配信します。
  ///
  /// 一覧に一致した URL に対して、`assets/static/` 配下のファイルを返します。
  /// アプリの更新でアセットが入れ替わるため、内容から算出した `ETag` を付けて
  /// 毎回検証させます。
  ///
  /// [request] 受信したHTTPリクエスト。
  /// [path] 配信するファイルのパス。
  ///
  /// Returns: 静的リソースのHTTPレスポンス。アセットを読み込めない場合は
  ///   `null` を返し、呼び出し側で上流への転送へ委ねます。
  Future<shelf.Response?> _serveStaticResource(
    shelf.Request request,
    String path,
  ) async {
    final assetKey =
        _staticResourceAssetMap[_normalizeStaticResourceRequestPath(path)];
    if (assetKey == null) {
      return null;
    }

    final Uint8List assetBytes;
    try {
      final assetData = await rootBundle.load(assetKey);
      assetBytes = assetData.buffer.asUint8List(
        assetData.offsetInBytes,
        assetData.lengthInBytes,
      );
    } catch (_) {
      // 一覧に載っていても実体を読めない場合があるため、上流解決へ戻す
      return null;
    }

    final entityTag = _resolveStaticResourceEntityTag(assetKey, assetBytes);
    final headers = <String, String>{
      'X-Static-Resource': 'true',
      'ETag': entityTag,
      // アプリ更新で内容が変わるため、WebView 側にも毎回検証させる
      'Cache-Control': 'no-cache',
    };

    if (_matchesIfNoneMatch(request, entityTag)) {
      return shelf.Response.notModified(headers: headers);
    }

    final responseHeaders = <String, String>{
      'Content-Type': _getMimeType(path),
      ...headers,
    };

    if (request.method.toUpperCase() == 'HEAD') {
      return shelf.Response.ok(null, headers: responseHeaders);
    }

    return shelf.Response.ok(assetBytes, headers: responseHeaders);
  }

  /// 静的リソースの `ETag` を返します。
  ///
  /// 同梱アセットはプロセス実行中に変化しないため、初回に算出した値を
  /// asset key ごとに保持し、以降の要求ではハッシュを計算し直しません。
  ///
  /// [assetKey] アセットの識別子。
  /// [assetBytes] アセットのバイト列。
  ///
  /// Returns: 引用符で囲んだ `ETag` の値。
  String _resolveStaticResourceEntityTag(
      String assetKey, Uint8List assetBytes) {
    return _staticResourceEntityTags.putIfAbsent(assetKey, () {
      final digest = sha256.convert(assetBytes).toString();
      return '"${digest.substring(0, 16)}"';
    });
  }

  /// `If-None-Match` が指定の `ETag` に一致するかどうかを返します。
  ///
  /// [request] 受信したHTTPリクエスト。
  /// [entityTag] 比較対象の `ETag`。
  ///
  /// Returns: 一致する場合は `true`。
  bool _matchesIfNoneMatch(shelf.Request request, String entityTag) {
    final ifNoneMatch = request.headers['if-none-match'];
    if (ifNoneMatch == null || ifNoneMatch.isEmpty) {
      return false;
    }

    return ifNoneMatch
        .split(',')
        .map((value) => value.trim())
        .any((value) => value == entityTag || value == '*');
  }

  /// 応答 HTML / CSS 内のミラー対象 origin の URL を proxy 経路へ書き換えます。
  ///
  /// 保存時ではなく応答時に書き換えます。キャッシュには書き換える前の本文
  /// （gzip は解凍した本文）を残せるため、オンラインとオフラインのどちらの経路でも同じ変換を
  /// 通せます。設定から origin を外せば、保存済みの応答も元の URL に戻ります。
  ///
  /// 本文は `latin1` で読み書きします。URL と対象の構文は ASCII の範囲に
  /// 収まるため、文字コードが何であってもバイト列をそのまま保てます。
  ///
  /// [request] 受信した要求。
  /// [response] 返却しようとしている応答。
  ///
  /// Returns: 書き換え後の応答。対象外の場合は [response] をそのまま返します。
  Future<shelf.Response> _decorateResponseForMirroredOrigins({
    required shelf.Request request,
    required shelf.Response response,
  }) async {
    if (_mirroredOrigins.isEmpty) {
      return response;
    }

    // 本文を持たない応答には書き換える対象が無い
    if (response.statusCode != HttpStatus.ok ||
        request.method.toUpperCase() == 'HEAD') {
      return response;
    }

    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    final isHtml = contentType.contains('text/html');
    final isCss = contentType.contains('text/css');
    if (!isHtml && !isCss) {
      return response;
    }

    // 解凍できなかった本文や、proxy が求めない方式（br など）で圧縮された
    // 本文は解釈できない
    final contentEncoding =
        (response.headers['content-encoding'] ?? '').trim().toLowerCase();
    if (contentEncoding.isNotEmpty && contentEncoding != 'identity') {
      return response;
    }

    final baseUri = _tryBuildUpstreamUriFromPathAndQuery(
      path: request.url.path,
      query: request.url.query,
    );
    if (baseUri == null) {
      return response;
    }

    final Uint8List bodyBytes;
    try {
      bodyBytes = await _readMessageBytes(response.read());
    } catch (_) {
      // 本文を読めない応答は書き換えずに諦める
      return response;
    }

    final originalBody = latin1.decode(bodyBytes, allowInvalid: true);
    final rewrittenBody = isHtml
        ? _rewriteMirroredOriginReferences(originalBody, baseUri)
        : _rewriteMirroredOriginCss(originalBody, baseUri);

    // 本文は既に読み終えているため、変換が無くても組み立て直す
    var responseBytes = bodyBytes;
    if (!identical(rewrittenBody, originalBody)) {
      try {
        responseBytes = Uint8List.fromList(latin1.encode(rewrittenBody));
      } catch (_) {
        responseBytes = bodyBytes;
      }
    }

    return response.change(
      body: responseBytes,
      // 既存のヘッダは change が引き継ぐ。展開して渡すと複数行の Set-Cookie が
      // 1 行へ連結されるため、変える値だけ渡す
      headers: {'Content-Length': responseBytes.length.toString()},
    );
  }

  /// HTML 内のミラー対象 origin の参照 URL を proxy 経路へ書き換えます。
  ///
  /// 対象はウォームアップの参照抽出と同じで、資源を指すタグの属性と
  /// `<style>` 要素内の CSS です。書き換えた資源が
  /// `warmupCache(followReferences: true)` の対象から漏れないようにするため、
  /// 判定は共通の正規表現に寄せています。
  ///
  /// [html] 応答本文。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 書き換え後の HTML。対象が無い場合は [html] をそのまま返します。
  String _rewriteMirroredOriginReferences(String html, Uri baseUri) {
    final tagRewrittenHtml = _rewriteMirroredOriginTags(html, baseUri);
    return _rewriteMirroredOriginStyleElements(tagRewrittenHtml, baseUri);
  }

  /// HTML の `<style>` 要素内のミラー対象 origin の参照 URL を書き換えます。
  ///
  /// [html] 応答本文。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 書き換え後の HTML。対象が無い場合は [html] をそのまま返します。
  String _rewriteMirroredOriginStyleElements(String html, Uri baseUri) {
    var changed = false;
    final rewrittenHtml = html.replaceAllMapped(_styleElementPattern, (match) {
      final css = match.group(2) ?? '';
      final rewrittenCss = _rewriteMirroredOriginCss(css, baseUri);
      if (identical(rewrittenCss, css)) {
        return match[0]!;
      }

      changed = true;
      return '${match.group(1)}$rewrittenCss${match.group(3)}';
    });

    return changed ? rewrittenHtml : html;
  }

  /// CSS 内のミラー対象 origin の参照 URL を proxy 経路へ書き換えます。
  ///
  /// `url()` と `@import` を対象とし、コメント内の URL には触れません。
  /// 対象は絶対 URL（`//` で始まるものを含む）と `/` で始まるルート相対 URL
  /// で、[baseUri] で解決してミラー対象 origin を指す場合だけ書き換えます。
  /// 中継した CSS 内のルート相対 URL は、そのままではブラウザが proxy 経由で
  /// 設定済み origin へ要求してしまうため書き換えます。`../x` のような
  /// パス相対 URL は、中継用のパスが元の origin を保つためブラウザが正しく
  /// 解決します。書き換えると本文が変わり `integrity` の検証に失敗するため、
  /// 触れません。
  ///
  /// [css] CSS 本文。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 書き換え後の CSS。対象が無い場合は [css] をそのまま返します。
  String _rewriteMirroredOriginCss(String css, Uri baseUri) {
    var changed = false;
    final rewrittenCss = css.replaceAllMapped(_cssReferencePattern, (match) {
      final matchedText = match[0]!;
      final rawUrl = _cssReferenceUrlOf(match);
      if (rawUrl == null || _isPathRelativeReference(rawUrl.trim())) {
        return matchedText;
      }

      final rewrittenText = _replaceReferenceValue(
        matchedText,
        rawUrl,
        baseUri,
      );
      if (!identical(rewrittenText, matchedText)) {
        changed = true;
      }
      return rewrittenText;
    });

    return changed ? rewrittenCss : css;
  }

  /// パス相対の参照 URL かどうかを返します。
  ///
  /// [url] 前後の空白を取り除いた URL。
  ///
  /// Returns: スキームを持たず `/` でも始まらない場合は `true`。
  bool _isPathRelativeReference(String url) {
    return !url.startsWith('/') && !_urlSchemePattern.hasMatch(url);
  }

  /// 照合した参照の値がミラー対象 origin を指す場合に値だけを差し替えます。
  ///
  /// [matchedText] 照合した文字列全体。値は末尾の引用符や括弧の直前にあります。
  /// [rawUrl] 照合から取り出した URL。無い場合は `null`。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 差し替え後の文字列。対象外の場合は [matchedText] をそのまま
  ///   返します。
  String _replaceReferenceValue(
    String matchedText,
    String? rawUrl,
    Uri baseUri,
  ) {
    if (rawUrl == null) {
      return matchedText;
    }

    final trimmedUrl = rawUrl.trim();
    if (trimmedUrl.isEmpty) {
      return matchedText;
    }

    final proxyPath = _tryBuildMirroredProxyPathForReference(
      trimmedUrl,
      baseUri,
    );
    if (proxyPath == null) {
      return matchedText;
    }

    // 引用符や空白の書き方を保つため、値の部分だけを差し替える
    final valueStart = matchedText.lastIndexOf(trimmedUrl);
    if (valueStart < 0) {
      return matchedText;
    }

    return matchedText.substring(0, valueStart) +
        proxyPath +
        matchedText.substring(valueStart + trimmedUrl.length);
  }

  /// HTML の資源を指すタグの属性にある参照 URL を proxy 経路へ書き換えます。
  ///
  /// [html] 応答本文。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 書き換え後の HTML。対象が無い場合は [html] をそのまま返します。
  String _rewriteMirroredOriginTags(String html, Uri baseUri) {
    final buffer = StringBuffer();
    var copiedUpTo = 0;

    for (final tagMatch in _referenceTagPattern.allMatches(html)) {
      final tagName = (tagMatch.group(1) ?? '').toLowerCase();
      final attributes = tagMatch.group(2) ?? '';

      // canonical や alternate は資源ではなく別ページを指すため書き換えない
      if (tagName == 'link' && !_isResourceLinkTag(attributes)) {
        continue;
      }

      final rewrittenAttributes =
          _rewriteMirroredOriginAttributes(attributes, baseUri);
      if (rewrittenAttributes == attributes) {
        continue;
      }

      // 属性部は必ずタグ末尾の `>` の直前で終わるため、位置を逆算できる
      final attributesEnd = tagMatch.end - 1;
      final attributesStart = attributesEnd - attributes.length;
      buffer.write(html.substring(copiedUpTo, attributesStart));
      buffer.write(rewrittenAttributes);
      copiedUpTo = attributesEnd;
    }

    if (copiedUpTo == 0) {
      return html;
    }

    buffer.write(html.substring(copiedUpTo));
    return buffer.toString();
  }

  /// タグの属性部にある参照 URL を proxy 経路へ書き換えます。
  ///
  /// [attributes] タグの属性部。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: 書き換え後の属性部。
  String _rewriteMirroredOriginAttributes(String attributes, Uri baseUri) {
    return attributes.replaceAllMapped(_referenceUrlPattern, (match) {
      return _replaceReferenceValue(
        match[0]!,
        match.group(1) ?? match.group(2) ?? match.group(3),
        baseUri,
      );
    });
  }

  /// 参照 URL がミラー対象 origin を指す場合に proxy 経路のパスを返します。
  ///
  /// [rawUrl] HTML に書かれていた URL。
  /// [baseUri] 相対 URL の解決に使う upstream URI。
  ///
  /// Returns: proxy が受け付けるパス。対象外の場合は `null`。
  String? _tryBuildMirroredProxyPathForReference(String rawUrl, Uri baseUri) {
    if (_isNonFetchableReferenceUrl(rawUrl)) {
      return null;
    }

    final Uri resolvedUri;
    try {
      resolvedUri = baseUri.resolve(rawUrl);
    } catch (_) {
      return null;
    }

    // 設定済み origin は通常の proxy パスで届くため書き換えない
    if (_isSameOriginAsConfiguredOrigin(resolvedUri)) {
      return null;
    }

    return _buildMirroredProxyPath(resolvedUri);
  }

  /// HTMLレスポンスに WebStorage 継承用スクリプトを注入します。
  Future<shelf.Response> _decorateResponseForWebStorageInheritance({
    required shelf.Request request,
    required shelf.Response response,
  }) async {
    if (_config?.enableWebStorageInheritance != true) {
      return response;
    }

    final contentType = response.headers['content-type'] ?? '';
    if (!contentType.toLowerCase().contains('text/html')) {
      return response;
    }

    // 解凍できなかった本文や、proxy が求めない方式で圧縮された本文は
    // 文字列として読めない
    final contentEncoding =
        (response.headers['content-encoding'] ?? '').trim().toLowerCase();
    if (contentEncoding.isNotEmpty && contentEncoding != 'identity') {
      return response;
    }

    final responseBody = await response.readAsString();
    final script = '''
<script id="__offline_web_proxy_web_storage_bridge">
window.__offline_web_proxy_web_storage_bridge = {
  snapshotUrl: '/__offline_web_proxy/web_storage/snapshot'
};
</script>
''';

    var updatedBody = responseBody;
    if (updatedBody.contains('</body>')) {
      updatedBody = updatedBody.replaceFirst(
        '</body>',
        '$script</body>',
      );
    } else if (updatedBody.contains('</html>')) {
      updatedBody = updatedBody.replaceFirst(
        '</html>',
        '$script</html>',
      );
    } else {
      updatedBody = '$updatedBody$script';
    }

    return response.change(
      body: utf8.encode(updatedBody),
      // 既存のヘッダは change が引き継ぐ。展開して渡すと複数行の Set-Cookie が
      // 1 行へ連結されるため、変える値だけ渡す
      headers: {
        'Content-Length': utf8.encode(updatedBody).length.toString(),
      },
    );
  }

  /// リクエストから上流サーバのURLを構築します。
  String _buildUpstreamUrl(shelf.Request request) {
    return _buildUpstreamUriFromParts(
      path: request.url.path,
      query: request.url.query,
    ).toString();
  }

  /// オンライン時のHTTPリクエストを処理します。
  ///
  /// キャッシュ優先でレスポンスし、ミスの場合は上流サーバに転送。
  /// GETリクエストのレスポンスはキャッシュし、
  /// 非-GETリクエストは失敗時にキューに保存します。
  ///
  /// [request] 処理するHTTPリクエスト。
  ///
  /// Returns: HTTPレスポンス。
  Future<shelf.Response> _handleOnlineRequest(shelf.Request request) async {
    // 応答キャッシュを開き終わるのを待つ場合も、受け付けてから requestTimeout
    // を超えて待たせない
    final deadline =
        DateTime.now().add(_config?.requestTimeout ?? _defaultRequestTimeout);
    // キューへ入れる場合は、受け付けた時点の持ち主を記録する。上流が応答を
    // 待たせている間に別の利用者がログインしても、その利用者の要求にしない
    final queueOwner = _currentQueueOwner;
    final upstreamUrl = _buildUpstreamUrl(request);
    final cacheKey = _generateCacheKey(upstreamUrl);

    // NOTE: read系以外は、失敗時のキュー保存や再送のためにボディを保持する必要がある。
    // shelf.Request のストリームは一度しか読めないため、ここで一度だけ読み取り
    // 上流転送とキュー保存で共有する。
    // 上限を超える本文は、転送もキュー保存もせず振り分けの側で 413 にする
    final Uint8List? requestBodyBytes = _isReadRequestMethod(request.method)
        ? null
        : await _readRequestBodyBytes(request);

    // 転送とキュー再送で同じキーを使い、timeout 後の再送を上流が重複と判別できるようにする
    final ({String value, bool suppliedByClient})? idempotency =
        _isReadRequestMethod(request.method) ||
                !(_config?.enableIdempotencyKey ?? true)
            ? null
            : _resolveIdempotencyKey(request);

    // 初回転送と再送で同じ値を送り、オフラインで行った操作の発生時刻を伝える
    final String? acceptedAt =
        _isReadRequestMethod(request.method) ? null : _resolveAcceptedAt();

    // キューへ入れない規則は転送前に一度だけ判定し、各分岐で使い回す
    final QueueExcludeRule? queueExcludeRule =
        _isReadRequestMethod(request.method)
            ? null
            : _findQueueExcludeRule(request.method, request.url.path);

    // ログインの応答の Cookie で、持ち主を決める前にキューから送らないよう止める
    final holdsQueueOwnerGate = _enterQueueOwnerGateIfSignIn(request.url.path);

    // 応答を保存するときに、転送の間にログインが始まったり持ち主が
    // 変わったりしていないかを確かめるため、転送前の持ち主を控える
    final cacheOwner =
        _captureCacheOwner(holdsQueueOwnerGate: holdsQueueOwnerGate);

    // 上流サーバに転送
    try {
      if (holdsQueueOwnerGate) {
        // Cookie を保存してから持ち主を保存するまでに終了した場合に備え、
        // ログインを転送中であることを先に残す
        await _persistQueueOwner();
      }
      final result = await _forwardToUpstream(
        request,
        requestBodyBytes: requestBodyBytes,
        idempotencyKey: idempotency?.value,
        acceptedAt: acceptedAt,
        // 持ち主を決めるログインでは、Cookie の保存を持ち主の決定と同じ
        // ロックの中で行う
        storeCookies: !holdsQueueOwnerGate,
      );

      // 上流が応答した時点で到達可能と判定する（4xx / 5xx でもサーバは生きている）
      _recordUpstreamSuccess();

      // ログインが成功した場合は、持ち主を決めて、認証待ちで止めたキューを
      // 再開する。応答の Cookie は先に保存するため、新しいセッションで送られる
      if (holdsQueueOwnerGate) {
        // 並行したログインでも、応答が届いた順に Cookie と持ち主をそろえて
        // 確定させる
        try {
          await _queueOwnerLock.synchronized(() async {
            // ロックの外で Cookie が書かれた場合は、持ち主を決めない
            final cookieWriteGeneration = _outOfLockCookieWriteGeneration;
            await _storeResponseCookies(
              requestUri: result.upstreamUri,
              setCookieHeaders: result.setCookieHeaders,
              fromMirroredOrigin:
                  !_isSameOriginAsConfiguredOrigin(result.upstreamUri),
            );
            await _handleSignInResponse(
              request,
              requestBody: requestBodyBytes,
              statusCode: result.statusCode,
              responseHeaders: result.headers,
              responseBody: result.bodyBytes,
              cookieWriteGeneration: cookieWriteGeneration,
            );
          }, timeout: _storageLockTimeout);
        } on TimeoutException {
          // 他のログインと順序をそろえられないため、Cookie は保存するが、
          // 持ち主は決めずに一時停止する。ログインの応答はそのまま返す。
          // ロックを持っている側が、この Cookie と食い違う持ち主を決めないよう、
          // 書く前に知らせる
          _outOfLockCookieWriteGeneration++;
          await _storeResponseCookies(
            requestUri: result.upstreamUri,
            setCookieHeaders: result.setCookieHeaders,
            fromMirroredOrigin:
                !_isSameOriginAsConfiguredOrigin(result.upstreamUri),
          );
          await _pauseQueueForUnresolvedOwner();
        }
      } else {
        await _handleSignInResponse(
          request,
          requestBody: requestBodyBytes,
          statusCode: result.statusCode,
          responseHeaders: result.headers,
          responseBody: result.bodyBytes,
        );
      }

      // 中継先の Cookie は Jar にだけ保存し、WebView へは返さない。返すと
      // proxy origin の Cookie として保存され、設定済み origin へ送られるため
      final webViewSetCookieHeaders =
          _isSameOriginAsConfiguredOrigin(result.upstreamUri)
              ? result.setCookieHeaders
              : const <String>[];

      final redirectResponse = _tryBuildHandledRedirectResponse(
        request: request,
        upstreamRequestUri: result.upstreamUri,
        statusCode: result.statusCode,
        headers: result.headers,
        setCookieHeaders: webViewSetCookieHeaders,
        bodyBytes: result.bodyBytes,
      );
      if (redirectResponse != null) {
        _cacheMisses++;
        return redirectResponse;
      }

      // 複数の Set-Cookie は 1 行へ連結すると先頭しか効かないため、行を分けて返す
      final response = shelf.Response(
        result.statusCode,
        body: result.bodyBytes is Uint8List
            ? result.bodyBytes
            : Uint8List.fromList(result.bodyBytes),
        headers: _withSeparateSetCookieHeaders(
          result.headers,
          webViewSetCookieHeaders,
        ),
      );
      final finalResponse = await _decorateResponseForWebStorageInheritance(
        request: request,
        response: response,
      );

      // GETレスポンスをキャッシュ
      if (request.method == 'GET') {
        // Range要求（206）やRange付きGETをキャッシュすると
        // 同一URLの通常GET(200)のキャッシュを壊す可能性があるため避ける。
        final hasRange =
            request.headers.keys.any((k) => k.toLowerCase() == 'range');
        if (!hasRange && result.statusCode == 200) {
          // 保存できなくても応答自体は成立しているため、
          // 失敗を転送処理へ伝播させず、受け取れている応答をそのまま返す
          try {
            await _cacheResponseBytes(
              cacheKey,
              result.statusCode,
              result.headers,
              result.bodyBytes,
              eventUrl: request.url.toString(),
              sentAuthorization: result.sentAuthorization,
              sentCookies: result.sentCookies,
              cacheOwner: cacheOwner,
              allowNoStore: _resolveForceCacheAllowance(
                path: request.url.path,
                requestHeaders: request.headers,
                responseHeaders: result.headers,
                eventUrl: request.url.toString(),
              ),
            );
          } catch (e) {
            // 例外の文言には URL やヘッダの値が含まれ得るため、型名と区分だけを載せる
            _emitEvent(ProxyEventType.errorOccurred, request.url.toString(), {
              'phase': 'cacheResponse',
              'error': e.runtimeType.toString(),
              'reason': storageFailureEventReason,
            });
          }
        }
      }

      // read系以外のリクエストが失敗した場合はキューに保存。
      // 除外規則に一致する場合は保存だけを行わず、上流の応答をそのまま返す。
      String? queueId;
      if (!_isReadRequestMethod(request.method) &&
          result.statusCode >= 500 &&
          queueExcludeRule == null) {
        queueId = (await _queueRequest(
          request,
          owner: queueOwner,
          bodyBytes: requestBodyBytes,
          idempotency: idempotency,
          acceptedAt: acceptedAt,
        ))
            .queueId;
      }

      _cacheMisses++;
      // read系の 4xx/5xx は upstream 応答をそのまま返し、
      // キャッシュフォールバックは timeout 時だけに限定する。
      // ボディを含む新しいレスポンスを返す
      if (queueId == null) {
        return finalResponse;
      }

      // 応答は upstream のまま返しつつ、再送予定であることを伝える
      return finalResponse.change(headers: {
        'X-Offline-Queued': '1',
        'X-Offline-Queue-Id': queueId,
      });
    } catch (e) {
      if (_shouldCountUpstreamFailure(e)) {
        _recordUpstreamFailure();
      }

      // 上流へ到達できなかった read 系だけキャッシュフォールバックを許可
      if (_isReadRequestMethod(request.method) &&
          _isUpstreamUnreachableError(e)) {
        final cachedEntry = await _loadCachedFallbackEntry(
          cacheKey,
          maxWait: _remainingUntil(deadline),
          eventUrl: request.url.toString(),
        );
        if (cachedEntry != null &&
            _shouldServeCachedFallback(cachedEntry.status)) {
          _cacheHits++;
          _emitEvent(ProxyEventType.cacheStaleUsed, request.url.toString(), {});
          return _buildCachedReadResponse(
            request,
            cachedResponse: cachedEntry.response,
            rangeEntry: cachedEntry.rangeEntry,
          );
        }

        return _buildUpstreamUnreachableResponse(request);
      } else if (!_isReadRequestMethod(request.method)) {
        if (queueExcludeRule != null) {
          // 後から送っても意味が無い更新系は、成功に見せずその場で返す
          return _buildQueueExcludedResponse(queueExcludeRule);
        }

        final saved = await _queueRequest(
          request,
          owner: queueOwner,
          bodyBytes: requestBodyBytes,
          idempotency: idempotency,
          acceptedAt: acceptedAt,
        );
        return _buildQueuedResponse(saved);
      }

      return shelf.Response.internalServerError(
          body: '上流サーバエラー', headers: {'Connection': 'close'});
    } finally {
      if (holdsQueueOwnerGate) {
        await _leaveQueueOwnerGate();
      }
    }
  }

  /// 締め切りまでの残り時間を返します。
  ///
  /// 1 リクエストの待ち時間が段階ごとに積み上がらないよう、各段階の
  /// タイムアウトに使います。
  ///
  /// [deadline] リクエスト全体の締め切り。
  ///
  /// Returns: 残り時間。既に超過している場合は [Duration.zero]。
  Duration _remainingUntil(DateTime deadline) {
    final remaining = deadline.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// 要求または応答の本文をバイト列として読み出します。
  ///
  /// 本文のストリームは一度しか読めないため、読み直しが必要な処理では
  /// 呼び出し側でバイト列を保持します。shelf は要求と応答の基底クラスを
  /// 公開していないため、ストリームを受け取ります。
  ///
  /// [maxBytes] を指定した場合は、読みながら数え、超えた時点で読んだ分を捨て、
  /// 残りを保持せずに読み捨ててから [_RequestBodyTooLargeException] を送出
  /// します。読み残しがあるまま接続を閉じると、クライアントへ RST が届き、
  /// 応答を受け取れないためです。読み捨てる量が
  /// [_maxDiscardedRequestBodyBytes] を超えた場合は、そこで読むのをやめます
  /// （応答の後に接続が閉じられ、クライアントは応答を受け取れないことがあります）。
  ///
  /// [body] 読み出す本文のストリーム。
  /// [maxBytes] 受け付ける本文の上限（バイト）。`null` の場合は上限なし。
  ///
  /// Returns: 本文のバイト列。
  ///
  /// Throws:
  ///   * [_RequestBodyTooLargeException] 本文が [maxBytes] を超えた場合。
  Future<Uint8List> _readMessageBytes(
    Stream<List<int>> body, {
    int? maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in body) {
      total += chunk.length;
      if (maxBytes == null || total <= maxBytes) {
        builder.add(chunk);
        continue;
      }

      // 上限を超えた本文は保持しない
      if (builder.isNotEmpty) {
        builder.clear();
      }
      if (total - maxBytes > _maxDiscardedRequestBodyBytes) {
        // ループを抜けると購読が取り消され、残りの本文は読まない
        throw _RequestBodyTooLargeException(maxBytes);
      }
    }
    if (maxBytes != null && total > maxBytes) {
      throw _RequestBodyTooLargeException(maxBytes);
    }
    return builder.takeBytes();
  }

  /// 要求本文を、受け付ける上限の範囲で読み出します。
  ///
  /// `Content-Length` を先に見て、上限を超える場合は本文を保持せずに
  /// [_RequestBodyTooLargeException] を送出します。このとき、超えた量が
  /// [_maxDiscardedRequestBodyBytes] 以下なら、クライアントが応答を受け取れる
  /// よう本文を読み捨ててから送出し、それより大きい場合は読まずに送出します。
  /// `Content-Length` が無い（chunked の）場合は、読みながら数えて超えた時点で
  /// 同じように扱います（[_readMessageBytes]）。
  ///
  /// [request] 本文を読む要求。
  /// [maxBytes] 受け付ける本文の上限（バイト）。省略した場合は
  ///   [ProxyConfig.maxRequestBodyBytes]。
  ///
  /// Returns: 本文のバイト列。
  ///
  /// Throws:
  ///   * [_RequestBodyTooLargeException] 本文が上限を超える場合。
  Future<Uint8List> _readRequestBodyBytes(
    shelf.Request request, {
    int? maxBytes,
  }) async {
    final limit =
        maxBytes ?? _config?.maxRequestBodyBytes ?? _defaultMaxRequestBodyBytes;
    final declaredLength = request.contentLength;
    if (declaredLength != null && declaredLength > limit) {
      if (declaredLength - limit <= _maxDiscardedRequestBodyBytes) {
        // 保持せずに読み捨て、応答の後も接続を正しく閉じられるようにする
        await request.read().drain<void>();
      }
      throw _RequestBodyTooLargeException(limit);
    }
    return await _readMessageBytes(request.read(), maxBytes: limit);
  }

  /// 要求本文が上限を超えた場合の `413` 応答を生成します。
  ///
  /// キューへは入れないため `X-Offline-Queued: 0` を付け、WebView が保存
  /// しないよう `no-store` にします。本文を読み切っていない場合があるため、
  /// 同じ接続で後続の要求を送らせないよう接続を閉じます。
  ///
  /// Returns: `413 Payload Too Large` の応答。
  shelf.Response _buildPayloadTooLargeResponse() {
    return shelf.Response(
      HttpStatus.requestEntityTooLarge,
      body: '{"queued":false,"error":"request_body_too_large"}',
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
        'X-Offline-Queued': '0',
        'Connection': 'close',
      },
    );
  }

  /// read系メソッドかどうかを判定します。
  bool _isReadRequestMethod(String method) {
    final normalizedMethod = method.toUpperCase();
    return normalizedMethod == 'GET' || normalizedMethod == 'HEAD';
  }

  /// 上流へ到達できなかった失敗かどうかを判定します。
  ///
  /// 接続拒否、名前解決失敗、接続中の切断、TLS ハンドシェイク失敗、
  /// 上流応答の解析失敗、request timeout の超過を対象とします。
  /// upstream がステータス行とヘッダを返し終えた応答（4xx / 5xx を含む）は
  /// 該当しません。
  ///
  /// [error] 上流リクエストで発生した例外。
  ///
  /// Returns: 上流へ到達できなかった場合は `true`。
  bool _isUpstreamUnreachableError(Object error) {
    return error is _UpstreamSlotTimeoutException ||
        error is TimeoutException ||
        error is SocketException ||
        error is HandshakeException ||
        error is HttpException ||
        error is http.ClientException;
  }

  /// フォールバックに利用可能なキャッシュエントリを読み込みます。
  ///
  /// 応答キャッシュを開いている途中なら、[maxWait] を上限に開き終わるのを
  /// 待ちます。
  ///
  /// 持ち主のタグ（[cacheOwnerTagField]）を持つ記録は、現在の持ち主と
  /// 一致する場合だけ返します（[_isCacheOwnerMatched]）。一致しない場合は
  /// 本文を読まずにミスとし、[ProxyEventType.cacheMiss]
  /// （`reason: ownerMismatch`）を発行します。オフライン、上流へ到達
  /// できない場合、上流を遮断している間のいずれの読み取りもここを通ります。
  ///
  /// [cacheKey] キャッシュのキー。
  /// [maxWait] 開き終わるのを待つ時間の上限。
  /// [eventUrl] ミスを知らせるイベントに載せる URL。
  ///
  /// Returns: 読み込んだエントリ。無い場合、上限までに開き終わらなかった
  ///   場合、持ち主が一致しない場合は `null`。
  Future<
      ({
        CacheStatus status,
        shelf.Response response,
        ({
          int statusCode,
          Map<String, String> headers,
          Uint8List bodyBytes,
        })? rangeEntry,
      })?> _loadCachedFallbackEntry(
    String cacheKey, {
    required Duration maxWait,
    required String eventUrl,
  }) async {
    final store = await _waitForCacheStore(timeout: maxWait);
    final metadata = store?.metadata(cacheKey);
    if (metadata != null && !_isCacheOwnerMatched(metadata)) {
      // 別の利用者の応答を返さない。本文は読まない
      _emitEvent(ProxyEventType.cacheMiss, eventUrl, {
        'reason': 'ownerMismatch',
      });
      return null;
    }
    final data = await store?.read(cacheKey);
    if (data == null) {
      return null;
    }
    if (!_isCacheOwnerMatched(data)) {
      // 確かめた後に別の持ち主の応答で置き換えられた場合
      _emitEvent(ProxyEventType.cacheMiss, eventUrl, {
        'reason': 'ownerMismatch',
      });
      return null;
    }

    final response = _responseFromCacheData(data);
    if (response == null) {
      return null;
    }

    return (
      status: _determineStatus(data),
      response: response,
      rangeEntry: _cachedBytesEntryFromData(data),
    );
  }

  /// キャッシュ状態がフォールバック対象かどうかを返します。
  bool _shouldServeCachedFallback(CacheStatus status) =>
      status != CacheStatus.expired;

  /// 保存済みキャッシュから read系レスポンスを構築します。
  shelf.Response _buildCachedReadResponse(
    shelf.Request request, {
    required shelf.Response cachedResponse,
    required ({
      int statusCode,
      Map<String, String> headers,
      Uint8List bodyBytes,
    })? rangeEntry,
    Map<String, String>? extraHeaders,
  }) {
    if (request.method.toUpperCase() == 'HEAD') {
      // headers は複数行の値を 1 行へ連結するため、headersAll を使う
      return shelf.Response(
        cachedResponse.statusCode,
        headers: {
          if (extraHeaders != null) ...extraHeaders,
          ...cachedResponse.headersAll,
        },
      );
    }

    if (rangeEntry != null) {
      final rangeResponse = _tryBuildRangeResponseFromCache(
        request,
        cachedHeaders: rangeEntry.headers,
        cachedBodyBytes: rangeEntry.bodyBytes,
      );
      if (rangeResponse != null) {
        return extraHeaders == null
            ? rangeResponse
            : rangeResponse.change(
                headers: _missingHeaders(rangeResponse, extraHeaders),
              );
      }
    }

    return extraHeaders == null
        ? cachedResponse
        : cachedResponse.change(
            headers: _missingHeaders(cachedResponse, extraHeaders),
          );
  }

  /// 応答にまだ無いヘッダだけを取り出します。
  ///
  /// 既存のヘッダを展開して `change` へ渡すと、複数行の `Set-Cookie` が
  /// 1 行へ連結されるため、足すヘッダだけを渡すときに使います。
  ///
  /// [response] 足す先の応答。
  /// [headers] 足したいヘッダ。
  ///
  /// Returns: [response] に同じ名前のヘッダが無いものだけの Map。
  Map<String, String> _missingHeaders(
    shelf.Response response,
    Map<String, String> headers,
  ) {
    return {
      for (final entry in headers.entries)
        if (!response.headers.containsKey(entry.key)) entry.key: entry.value,
    };
  }

  /// 上流へ到達できずキャッシュも使えない場合のレスポンスを返します。
  ///
  /// ページ遷移には人が読める HTML を返し、`fetch` や画像などの部品要求には
  /// [ProxyConfig.offlineMissResponse] を返します。
  ///
  /// キャッシュを使えなかったことを Web アプリ側が判別できるよう、
  /// オフライン時と同じ `X-Offline-Source: none` を付与します。リンク層は
  /// 接続済みのため `X-Offline` は付与しません。
  ///
  /// [request] 対象のHTTPリクエスト。
  ///
  /// Returns: 504 応答。HEAD の場合は本文を持ちません。
  shelf.Response _buildUpstreamUnreachableResponse(shelf.Request request) {
    if (request.method.toUpperCase() == 'HEAD') {
      return shelf.Response(HttpStatus.gatewayTimeout, headers: {
        'X-Offline-Source': 'none',
        'Connection': 'close',
      });
    }

    if (!_isNavigationRequest(request)) {
      return _buildConfiguredResponse(
        _config?.offlineMissResponse ?? _defaultOfflineMissResponse,
        extraHeaders: {
          'X-Offline-Source': 'none',
          'Connection': 'close',
        },
      );
    }

    final options =
        _buildOfflineRecoveryOptions(OfflineRecoveryPageKind.gatewayTimeout);
    final customContent = _config?.gatewayTimeoutHtml;
    final body = customContent != null && customContent.isNotEmpty
        ? applyOfflineRecoveryPlaceholder(customContent, options)
        : buildDefaultOfflineRecoveryPage(options);

    return shelf.Response(
      HttpStatus.gatewayTimeout,
      body: body,
      headers: {
        // 文字列の本文だけでは octet-stream になり、WebView が画面として扱えない場合がある
        'Content-Type': 'text/html; charset=utf-8',
        // 履歴移動で WebView が保存済みのページを再表示しないようにする
        'Cache-Control': 'no-store',
        'X-Offline-Source': 'none',
        'Connection': 'close',
      },
    );
  }

  /// オフライン時にキャッシュが使えない場合のレスポンスを返します。
  ///
  /// ページ遷移には人が読める HTML のフォールバックページを返します。
  /// `fetch` や画像などの部品要求には [ProxyConfig.offlineMissResponse] を
  /// 返します。既定では 504 と JSON を返し、200 と HTML で「成功したが
  /// 解釈できない応答」になる状態を避けます。
  ///
  /// [request] 対象のHTTPリクエスト。
  ///
  /// Returns: オフライン時のフォールバック応答。
  shelf.Response _buildOfflineCacheMissResponse(shelf.Request request) {
    if (request.method.toUpperCase() == 'HEAD') {
      return shelf.Response(HttpStatus.gatewayTimeout, headers: {
        'X-Offline': '1',
        'X-Offline-Source': 'none',
      });
    }

    if (!_isNavigationRequest(request)) {
      return _buildConfiguredResponse(
        _config?.offlineMissResponse ?? _defaultOfflineMissResponse,
        extraHeaders: {
          'X-Offline': '1',
          'X-Offline-Source': 'none',
        },
      );
    }

    return shelf.Response.ok(
      _getOfflineFallbackContent(),
      headers: {
        'Content-Type': 'text/html; charset=utf-8',
        // 履歴移動で WebView が保存済みの代替ページを再表示しないようにする
        'Cache-Control': 'no-store',
        'X-Offline': '1',
        'X-Offline-Source': 'fallback',
      },
    );
  }

  /// キューへ保存したことを伝えるレスポンスを生成します。
  ///
  /// 応答内容は [ProxyConfig.queuedResponse] で差し替えられます。既定では
  /// `202 Accepted` と JSON を返し、上流が処理した結果ではないことを
  /// Web アプリ側が判別できるようにします。判別をヘッダだけで行えるよう、
  /// `X-Offline-Queued` と `X-Offline-Queue-Id` を常に付与します。
  ///
  /// クライアント側で脆弱な接続を開いたままにするのを避けるため、
  /// オンライン経路とオフライン経路のどちらでも接続を閉じます。
  ///
  /// [saved] キューへの保存の結果（[_queueRequest]）。
  ///
  /// Returns: キュー投入を伝えるレスポンス。保存できなかった場合は 503 応答
  ///   （キューの上限による場合は本文に `"error":"queue_full"` を加え、保存
  ///   領域を使えない場合と区別できるようにします）。同じべき等性キーで
  ///   持ち主か内容の違う要求がキューにある場合は 422 応答
  ///   （`"error":"idempotency_key_conflict"`）。
  shelf.Response _buildQueuedResponse(_QueueSaveResult saved) {
    final queueId = saved.queueId;
    if (saved.idempotencyConflict) {
      // 別の要求の ID を返すと、その要求を照会・操作できてしまう
      return shelf.Response(
        HttpStatus.unprocessableEntity,
        body: '{"queued":false,"error":"idempotency_key_conflict"}',
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'X-Offline-Queued': '0',
          'Connection': 'close',
        },
      );
    }
    if (queueId == null) {
      // 保存できていない状態で成功に見せると、送信されないまま失われる
      return shelf.Response(
        HttpStatus.serviceUnavailable,
        body: saved.queueFull
            ? '{"queued":false,"error":"queue_full"}'
            : '{"queued":false}',
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'X-Offline-Queued': '0',
          'Connection': 'close',
        },
      );
    }

    final config = _config?.queuedResponse ?? _defaultQueuedResponse;

    return shelf.Response(
      config.statusCode,
      body: config.body,
      headers: {
        'Content-Type': config.contentType,
        'X-Offline-Queued': '1',
        'X-Offline-Queue-Id': queueId,
        'Connection': 'close',
      },
    );
  }

  /// ページ遷移（ナビゲーション）の要求かどうかを判定します。
  ///
  /// ナビゲーションには人が読める HTML を返し、`fetch` や画像などの
  /// 部品要求には Web アプリが解釈できる応答を返すために使います。
  ///
  /// [request] 判定するHTTPリクエスト。
  ///
  /// Returns: ページ遷移の要求と判断した場合は `true`。
  bool _isNavigationRequest(shelf.Request request) {
    // 現行のブラウザエンジンは全リクエストへ Sec-Fetch-Mode を付与する
    final fetchMode = request.headers['sec-fetch-mode']?.trim().toLowerCase();
    if (fetchMode != null && fetchMode.isNotEmpty) {
      return fetchMode == 'navigate';
    }

    // 付与しない環境では Accept で判断する
    final accept = request.headers['accept']?.toLowerCase() ?? '';
    return accept.contains('text/html');
  }

  /// 自動生成する応答を組み立てます。
  ///
  /// [config] 応答内容の設定。
  /// [extraHeaders] 応答へ追加するヘッダ。
  ///
  /// Returns: 設定に従ったレスポンス。
  shelf.Response _buildConfiguredResponse(
    ProxyResponseConfig config, {
    Map<String, String> extraHeaders = const {},
  }) {
    return shelf.Response(
      config.statusCode,
      body: config.body,
      headers: {
        'Content-Type': config.contentType,
        ...extraHeaders,
      },
    );
  }

  /// オフライン時のHTTPリクエストを処理します。
  ///
  /// read系リクエストはキャッシュから配信し、ミスの場合はオフラインフォールバック。
  /// read系以外のリクエストはオンライン復帰時の再送用にキューに保存します。
  ///
  /// [request] 処理するHTTPリクエスト。
  ///
  /// Returns: HTTPレスポンス。
  Future<shelf.Response> _handleOfflineRequest(shelf.Request request) async {
    // 受け付けた時点の持ち主を記録する。本文を読む間に別の利用者が
    // ログインしても、その利用者の要求にしない
    final queueOwner = _currentQueueOwner;
    if (_isReadRequestMethod(request.method)) {
      final upstreamUrl = _buildUpstreamUrl(request);
      final cacheKey = _generateCacheKey(upstreamUrl);
      // 開いている途中なら、requestTimeout を上限に開き終わるのを待つ
      final cachedEntry = await _loadCachedFallbackEntry(
        cacheKey,
        maxWait: _config?.requestTimeout ?? _defaultRequestTimeout,
        eventUrl: request.url.toString(),
      );

      if (cachedEntry != null &&
          _shouldServeCachedFallback(cachedEntry.status)) {
        _cacheHits++;
        _emitEvent(ProxyEventType.cacheHit, request.url.toString(), {});
        return _buildCachedReadResponse(
          request,
          cachedResponse: cachedEntry.response,
          rangeEntry: cachedEntry.rangeEntry,
          extraHeaders: {
            'X-Offline': '1',
            'X-Offline-Source': 'cache',
            'X-Cache-Status':
                cachedEntry.status == CacheStatus.stale ? 'stale' : 'hit',
          },
        );
      }

      // オフラインフォールバックを返却
      return _buildOfflineCacheMissResponse(request);
    } else {
      final excludeRule =
          _findQueueExcludeRule(request.method, request.url.path);
      if (excludeRule != null) {
        // 後から送っても意味が無い更新系は、成功に見せずその場で返す
        return _buildQueueExcludedResponse(excludeRule);
      }

      // read系以外のリクエストをキューに保存
      final saved = await _queueRequest(request, owner: queueOwner);
      // 上限や保存領域の都合で保存しなかった要求は、投入として知らせない
      final queueId = saved.queueId;
      if (queueId != null) {
        _emitEvent(ProxyEventType.requestQueued, request.url.toString(), {
          'queueId': queueId,
        });
      }

      return _buildQueuedResponse(saved);
    }
  }

  /// URLからキャッシュキーを生成します。
  ///
  /// URLを正規化してからSHA-256 ハッシュ値を算出し、
  /// 固定長で安全なキャッシュキーを生成します。
  ///
  /// [url] キャッシュキーを生成するURL。
  ///
  /// Returns: SHA-256ハッシュ値の16進数文字列（64文字）。
  String _generateCacheKey(String url) {
    final normalized = _normalizeUrl(url);
    // 正規化されたURLのSHA-256ハッシュを生成
    final bytes = utf8.encode(normalized);
    final digest = sha256.convert(bytes);
    return digest.toString();
  }

  /// URLを正規化します。
  ///
  /// 大文字小文字の統一、連続スラッシュの整理など、
  /// キャッシュキーの一意性を保つための正規化を行います。
  ///
  /// [url] 正規化するURL。
  ///
  /// Returns: 正規化されたURL。
  String _normalizeUrl(String url) {
    // 安全なURL正規化:
    // - スキームとホスト部分は小文字化
    // - パス内の連続するスラッシュは1つにまとめる
    // - クエリはそのまま保持
    try {
      final uri = Uri.parse(url);
      final scheme = uri.scheme.toLowerCase();
      final authority = uri.hasAuthority ? uri.authority.toLowerCase() : '';
      final path = uri.path.replaceAll(RegExp(r'/{2,}'), '/');
      final query = uri.hasQuery ? '?${uri.query}' : '';
      return '$scheme://$authority$path$query';
    } catch (e) {
      // パースできなければ大文字小文字のみ正規化して返す
      return url.toLowerCase();
    }
  }

  /// キャッシュデータからレスポンスを復元します。
  shelf.Response? _responseFromCacheData(Map data) {
    // キャッシュデータからレスポンスを再構築
    final statusCode = data['statusCode'] as int;
    // 保存時の Set-Cookie は返さない。キャッシュした後に更新されたセッションを
    // 古い値で上書きしないため
    final headers = _withoutSetCookieHeaders(
      Map<String, String>.from(data['headers'] as Map),
    );
    final body = data['body'];

    // 互換性: 旧バージョンは body を String で保存していた
    if (body is String) {
      return shelf.Response(statusCode, body: body, headers: headers);
    }
    if (body is Uint8List) {
      return shelf.Response(statusCode, body: body, headers: headers);
    }
    if (body is List<int>) {
      return shelf.Response(
        statusCode,
        body: Uint8List.fromList(body),
        headers: headers,
      );
    }

    // 未知の形式はキャッシュ不一致扱い
    return null;
  }

  /// キャッシュデータから Range 用エントリを復元します。
  ({
    int statusCode,
    Map<String, String> headers,
    Uint8List bodyBytes,
  })? _cachedBytesEntryFromData(Map data) {
    final statusCode = data['statusCode'] as int;
    final headers = Map<String, String>.from(data['headers'] as Map);
    final body = data['body'];

    if (body is Uint8List) {
      return (statusCode: statusCode, headers: headers, bodyBytes: body);
    }
    if (body is List<int>) {
      return (
        statusCode: statusCode,
        headers: headers,
        bodyBytes: Uint8List.fromList(body),
      );
    }

    // 旧バージョンの String body は Range 対応対象外
    return null;
  }

  shelf.Response? _tryBuildRangeResponseFromCache(
    shelf.Request request, {
    required Map<String, String> cachedHeaders,
    required Uint8List cachedBodyBytes,
  }) {
    String? rangeValue;
    request.headers.forEach((k, v) {
      if (k.toLowerCase() == 'range') rangeValue = v;
    });
    final range = rangeValue;
    if (range == null || range.isEmpty) return null;

    // 仕様: bytes=<start>-<end> の単一Rangeのみサポート
    final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range.trim());
    if (m == null) return null;

    final start = int.tryParse(m.group(1) ?? '');
    final end = int.tryParse(m.group(2) ?? '');
    if (start == null || end == null) return null;

    final total = cachedBodyBytes.length;
    if (total == 0) return null;
    if (start < 0 || end < start || start >= total) {
      return shelf.Response(416, headers: {
        'Content-Range': 'bytes */$total',
        'Accept-Ranges': 'bytes',
      });
    }

    final safeEnd = end >= total ? total - 1 : end;
    final slice = cachedBodyBytes.sublist(start, safeEnd + 1);

    final headers = Map<String, String>.from(cachedHeaders);
    headers['Accept-Ranges'] = 'bytes';
    headers['Content-Range'] = 'bytes $start-$safeEnd/$total';
    headers.removeWhere((k, _) => k.toLowerCase() == 'content-length');
    headers.removeWhere((k, _) => k.toLowerCase() == 'transfer-encoding');

    return shelf.Response(
      206,
      body: Uint8List.fromList(slice),
      // キャッシュから返すため、保存時の Set-Cookie は返さない
      headers: _withoutSetCookieHeaders(headers),
    );
  }

  /// 要求を上流へ転送し、応答を読み取ります。
  ///
  /// [request] 受信した要求。
  /// [requestBodyBytes] 読み取り済みの要求本文。`null` の場合は [request]
  ///   から読みます。
  /// [idempotencyKey] 上流へ送るべき等性キー。
  /// [acceptedAt] 上流へ送る受付時刻。
  /// [storeCookies] 応答の `Set-Cookie` を Cookie Jar へ保存する場合は
  ///   `true`。`false` の場合は呼び出し側で保存します（持ち主を決める
  ///   ログインで、持ち主の決定と同じロックの中で保存するため）。
  ///
  /// Returns: ステータス、`Set-Cookie` を 1 行へ連結したヘッダ、`Set-Cookie`
  /// の値の一覧、本文、転送先の URI、上流へ `Cookie` ヘッダと
  /// `Authorization` ヘッダを送ったかどうか（応答を利用者ごとのものとして
  /// 扱うかの判定に使います）。
  Future<
      ({
        int statusCode,
        Map<String, String> headers,
        List<String> setCookieHeaders,
        List<int> bodyBytes,
        Uri upstreamUri,
        bool sentCookies,
        bool sentAuthorization,
      })> _forwardToUpstream(
    shelf.Request request, {
    Uint8List? requestBodyBytes,
    String? idempotencyKey,
    String? acceptedAt,
    bool storeCookies = true,
  }) async {
    if (_config?.origin.isEmpty ?? true) {
      throw Exception('No upstream origin configured');
    }

    final uri = _buildUpstreamUriFromParts(
      path: request.url.path,
      query: request.url.query,
    );

    // HttpClientを再利用する（大量リクエストでの生成コストを削減）
    final client = _getOrCreateHttpClient();

    // 待ち時間が段階ごとに積み上がらないよう、1 リクエスト全体の締め切りを決める
    final deadline =
        DateTime.now().add(_config?.requestTimeout ?? _defaultRequestTimeout);

    // 同時上流接続数を制限してネイティブ側のリソース枯渇を防ぐ
    try {
      await _upstreamSemaphore.acquire(timeout: _remainingUntil(deadline));
    } on TimeoutException catch (e) {
      // 上流の状態とは無関係な混雑のため、到達性の判定と区別できるようにする
      throw _UpstreamSlotTimeoutException(e.message ?? '同時接続数の空き待ちがタイムアウトしました');
    }

    try {
      final ioRequest = await client
          .openUrl(request.method, uri)
          .timeout(_remainingUntil(deadline));
      ioRequest.followRedirects = false;
      final sentCredentials = await _copyRequestHeaders(
        request,
        ioRequest,
        upstreamUri: uri,
        // 設定済み origin 以外へ渡すヘッダを絞る。経路ではなく行き先で
        // 判定し、どの入口から来た要求でも同じ扱いにする。
        isMirroredOrigin: !_isSameOriginAsConfiguredOrigin(uri),
      );

      // 応答を受け取れずキューへ回った場合でも同じキーで再送できるようにする
      if (idempotencyKey != null && (_config?.enableIdempotencyKey ?? true)) {
        ioRequest.headers.set(
          _config?.idempotencyHeaderName ?? _defaultIdempotencyHeaderName,
          idempotencyKey,
        );
      }

      // 初回転送と再送で同じ値を送り、受け付けた時点を上流へ伝える
      _applyAcceptedAtHeader(ioRequest, acceptedAt);

      // read系以外のリクエストの場合はボディをコピー
      if (!_isReadRequestMethod(request.method)) {
        final bytes = requestBodyBytes ?? await _readRequestBodyBytes(request);
        if (bytes.isNotEmpty) {
          ioRequest.add(bytes);
        }
      }

      final ioResponse =
          await ioRequest.close().timeout(_remainingUntil(deadline));

      final bodyBytes = await _readResponseBytes(ioResponse, deadline);

      final headerSnapshot =
          ResponseHeaderSnapshot.fromHttpHeaders(ioResponse.headers);
      if (storeCookies) {
        await _storeResponseCookies(
          requestUri: uri,
          setCookieHeaders: headerSnapshot.setCookieHeaders,
          fromMirroredOrigin: !_isSameOriginAsConfiguredOrigin(uri),
        );
      }

      // キャッシュ・書き換え・WebView への応答は、すべて解凍後の本文で扱う
      final decoded = _decodeUpstreamBody(
        method: request.method,
        statusCode: ioResponse.statusCode,
        headers: _sanitizeResponseHeaders(headerSnapshot.flattenedHeaders),
        body: bodyBytes,
      );

      return (
        statusCode: ioResponse.statusCode,
        headers: decoded.headers,
        setCookieHeaders: headerSnapshot.setCookieHeaders,
        bodyBytes: decoded.body,
        upstreamUri: uri,
        sentCookies: sentCredentials.cookies,
        sentAuthorization: sentCredentials.authorization,
      );
    } finally {
      _upstreamSemaphore.release();
    }
  }

  /// リクエストヘッダを上流リクエストにコピーします。
  ///
  /// [request] 受信した要求。
  /// [ioRequest] 転送先の上流リクエスト。
  /// [upstreamUri] 転送先の upstream URI。
  /// [isMirroredOrigin] 設定済み origin 以外へ中継する場合は `true`。
  ///
  /// Returns: 上流へ `Cookie` ヘッダを付けたかどうか（Cookie Jar の Cookie と、
  ///   [ProxyConfig.forwardWebViewCookieNames] で許した WebView の Cookie
  ///   だけを数え、送らない秘密値の Cookie は数えません）と、`Authorization`
  ///   ヘッダを付けたかどうか（中継先へは送らないため数えません）。
  Future<({bool cookies, bool authorization})> _copyRequestHeaders(
    shelf.Request request,
    HttpClientRequest ioRequest, {
    required Uri upstreamUri,
    bool isMirroredOrigin = false,
  }) async {
    final connectionSpecificHeaders =
        _extractConnectionSpecificHeaders(request.headers);
    // 最初の転送はキューからの送信ではないため、画面が送った再送ヘッダは
    // 上流へ渡さない。画面のスクリプトから再送を装えないようにする。
    final replayHeaderName =
        _isReplayHeaderEnabled ? _replayHeaderName.toLowerCase() : null;
    request.headers.forEach((key, value) {
      if (key.toLowerCase() == replayHeaderName) {
        return;
      }
      if (_shouldForwardUpstreamHeader(
        key,
        connectionSpecificHeaders: connectionSpecificHeaders,
        dropCredentialHeaders: isMirroredOrigin,
      )) {
        ioRequest.headers.set(key, value);
      }
    });

    // 別 origin へは、WebView が proxy origin 向けに送った Cookie を渡さない。
    // proxy origin の Cookie は設定済み origin のものとして扱うため。
    final mergedCookieHeader = isMirroredOrigin
        ? await _buildCookieHeaderForUri(upstreamUri)
        : await _mergeCookieHeaderForUpstream(
            upstreamUri,
            _requestCookieHeader(request),
          );
    final sendsCookies =
        mergedCookieHeader != null && mergedCookieHeader.isNotEmpty;
    if (sendsCookies) {
      ioRequest.headers.set('cookie', mergedCookieHeader);
    }

    // 範囲の要求を圧縮した表現で受けると、範囲の位置が圧縮後のバイト列を指し、
    // 解凍できない。範囲の応答は保存しないため、経路で値を揃える前提も崩れない
    final hasRange =
        request.headers.keys.any((key) => key.toLowerCase() == 'range');
    ioRequest.headers.set(
      'accept-encoding',
      hasRange ? 'identity' : _upstreamAcceptEncoding,
    );
    return (
      cookies: sendsCookies,
      authorization: ioRequest.headers.value('authorization') != null,
    );
  }

  /// キュー再送時の保存済みヘッダを上流リクエストへ反映します。
  ///
  /// WebView 由来の保存ヘッダには `host` や `connection` など再送時に
  /// 不要または禁止される値が含まれるため、通常転送と同様にサニタイズします。
  /// 保存した `Cookie` も [ProxyConfig.forwardWebViewCookieNames] で絞ります。
  /// 0.25.0 以前は WebView の Cookie をすべて保存していたため、送る時点でも
  /// 絞る必要があります。
  ///
  /// [ioRequest] 再送する上流リクエスト。
  /// [upstreamUri] 再送先の URI。
  /// [requestHeaders] キューに保存したヘッダ。
  Future<void> _applyQueuedRequestHeaders(
    HttpClientRequest ioRequest, {
    required Uri upstreamUri,
    required Map<String, String> requestHeaders,
  }) async {
    final connectionSpecificHeaders =
        _extractConnectionSpecificHeaders(requestHeaders);
    requestHeaders.forEach((key, value) {
      if (_shouldForwardUpstreamHeader(
        key,
        connectionSpecificHeaders: connectionSpecificHeaders,
        dropContentLength: true,
      )) {
        ioRequest.headers.set(key, value);
      }
    });

    final mergedCookieHeader = await _mergeCookieHeaderForUpstream(
      upstreamUri,
      requestHeaders['cookie'],
    );
    if (mergedCookieHeader != null && mergedCookieHeader.isNotEmpty) {
      ioRequest.headers.set('cookie', mergedCookieHeader);
    }

    // 本文は読み捨てるが、転送と同じ値を送って上流から見た扱いを揃える
    ioRequest.headers.set('accept-encoding', _upstreamAcceptEncoding);
  }

  /// 上流送信用の Cookie ヘッダを構築します。
  ///
  /// Cookie Jar に保存された値を優先しつつ、Jar に存在しない Cookie は
  /// クライアント由来ヘッダから引き継ぎます。引き継ぐのは
  /// [ProxyConfig.forwardWebViewCookieNames] に含まれる名前だけです。
  /// 画面のスクリプトが置いた Cookie で、上流が信頼する Cookie を
  /// 差し込まれないようにするためです。
  ///
  /// [upstreamUri] 送信先 URI。
  /// [requestCookieHeader] クライアント由来の Cookie ヘッダ。キューに
  ///   保存したヘッダ（0.25.0 以前の、絞り込む前の値を含む）も渡します。
  ///
  /// Returns: 上流へ送る `Cookie` ヘッダ値。送信対象が無い場合は `null`。
  Future<String?> _mergeCookieHeaderForUpstream(
    Uri upstreamUri,
    String? requestCookieHeader,
  ) async {
    final webViewCookieHeader = _filterWebViewCookieHeader(
      requestCookieHeader,
    );
    final jarCookieHeader = await _buildCookieHeaderForUri(upstreamUri);
    if (jarCookieHeader == null || jarCookieHeader.isEmpty) {
      return webViewCookieHeader;
    }
    if (webViewCookieHeader == null || webViewCookieHeader.isEmpty) {
      return jarCookieHeader;
    }

    final jarCookies = _parseCookieHeaderPairs(jarCookieHeader);
    final mergedCookies = <MapEntry<String, String>>[...jarCookies];
    final jarCookieNames = jarCookies.map((entry) => entry.key).toSet();

    for (final cookie in _parseCookieHeaderPairs(webViewCookieHeader)) {
      if (!jarCookieNames.contains(cookie.key)) {
        mergedCookies.add(cookie);
      }
    }

    if (mergedCookies.isEmpty) {
      return null;
    }

    return mergedCookies
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
  }

  /// WebView 由来の `Cookie` ヘッダから、上流へ渡してよい Cookie だけを
  /// 残します。
  ///
  /// [ProxyConfig.forwardWebViewCookieNames] に含まれる名前だけを残します。
  /// `'*'` の場合は全件を残します。いずれの場合も秘密値の Cookie
  /// （[accessTokenCookieName]）は残しません。
  ///
  /// [cookieHeader] WebView 由来の `Cookie` ヘッダ値。
  ///
  /// Returns: 絞り込んだ `Cookie` ヘッダ値。残る Cookie が無い場合は `null`。
  String? _filterWebViewCookieHeader(String? cookieHeader) {
    if (cookieHeader == null || cookieHeader.isEmpty) {
      return null;
    }

    final allowedNames = _config?.forwardWebViewCookieNames ?? const <String>{};
    if (allowedNames.isEmpty) {
      return null;
    }
    final allowsAll = allowedNames.contains('*');

    final kept = _parseCookieHeaderPairs(cookieHeader).where(
      (cookie) =>
          cookie.key != accessTokenCookieName &&
          (allowsAll || allowedNames.contains(cookie.key)),
    );
    if (kept.isEmpty) {
      return null;
    }
    return kept.map((entry) => '${entry.key}=${entry.value}').join('; ');
  }

  /// 要求の `Cookie` ヘッダを、行が複数あっても 1 つの値にまとめて返します。
  ///
  /// shelf の [shelf.Request.headers] は同じ名前の行を `,` で連結するため、
  /// 2 行目の Cookie が 1 行目の最後の Cookie の値に紛れ、名前で絞れません。
  /// Cookie の区切りである `; ` で連結し直します。
  ///
  /// [request] 受信した要求。
  ///
  /// Returns: `; ` で連結した `Cookie` ヘッダ値。無い場合は `null`。
  String? _requestCookieHeader(shelf.Request request) {
    final values = request.headersAll['cookie'];
    if (values == null || values.isEmpty) {
      return null;
    }
    return values.join('; ');
  }

  /// キューへ保存するヘッダから、上流へ渡さない WebView の Cookie と
  /// [_untrustedForwardingHeaders] を取り除きます。
  ///
  /// [request] 受信した要求。`Cookie` は [_requestCookieHeader] で
  ///   まとめた値を、転送と同じ [_filterWebViewCookieHeader] で絞ります。
  ///
  /// Returns: 保存するヘッダ。残る Cookie が無い場合は `Cookie` を含みません。
  Map<String, String> _filterQueuedRequestHeaders(shelf.Request request) {
    final filtered = <String, String>{};
    String? cookieKey;
    request.headers.forEach((key, value) {
      final lowerKey = key.toLowerCase();
      if (lowerKey == 'cookie') {
        cookieKey = key;
        return;
      }
      if (_untrustedForwardingHeaders.contains(lowerKey)) {
        return;
      }
      filtered[key] = value;
    });

    final key = cookieKey;
    if (key != null) {
      final cookieHeader = _filterWebViewCookieHeader(
        _requestCookieHeader(request),
      );
      if (cookieHeader != null) {
        filtered[key] = cookieHeader;
      }
    }
    return filtered;
  }

  /// `Cookie` ヘッダ文字列を name/value の連想配列に変換します。
  ///
  /// [cookieHeader] は `Cookie` ヘッダ値です。
  /// 戻り値は出現順を保持した Cookie 名と値の一覧です。
  List<MapEntry<String, String>> _parseCookieHeaderPairs(String cookieHeader) {
    final cookies = <MapEntry<String, String>>[];

    for (final segment in cookieHeader.split(';')) {
      final trimmedSegment = segment.trim();
      if (trimmedSegment.isEmpty) {
        continue;
      }

      final separatorIndex = trimmedSegment.indexOf('=');
      if (separatorIndex <= 0) {
        continue;
      }

      final name = trimmedSegment.substring(0, separatorIndex).trim();
      final value = trimmedSegment.substring(separatorIndex + 1).trim();
      if (name.isEmpty) {
        continue;
      }

      cookies.add(MapEntry(name, value));
    }

    return cookies;
  }

  /// 指定したヘッダがHop-by-Hopヘッダかどうかを判定します。
  ///
  /// HTTPプロキシでは上流サーバに転送してはいけない
  /// ヘッダを特定します。
  ///
  /// [header] チェックするヘッダ名。
  ///
  /// Returns: Hop-by-Hopヘッダの場合は `true`。
  bool _isHopByHopHeader(String header) {
    const hopByHopHeaders = [
      'connection',
      'keep-alive',
      'upgrade',
      'proxy-authenticate',
      'proxy-authorization',
      'te',
      'trailers',
      'transfer-encoding',
    ];
    return hopByHopHeaders.contains(header.toLowerCase());
  }

  /// `Connection` ヘッダが指名する hop-by-hop ヘッダ名を抽出します。
  Set<String> _extractConnectionSpecificHeaders(Map<String, String> headers) {
    final connectionHeader = headers.entries
        .where((entry) => entry.key.toLowerCase() == 'connection')
        .map((entry) => entry.value)
        .cast<String?>()
        .firstWhere((value) => value != null && value.isNotEmpty,
            orElse: () => null);
    if (connectionHeader == null) {
      return const <String>{};
    }

    return connectionHeader
        .split(',')
        .map((value) => value.trim().toLowerCase())
        .where((value) => value.isNotEmpty)
        .toSet();
  }

  /// 要求元のアドレスや元の URL を名乗るため、上流へ渡さないヘッダ名の一覧
  /// （小文字）。
  ///
  /// 転送、別 origin への中継、キューへの保存、再送のいずれでも落とします。
  /// 0.25.0 以前に保存した要求にも含まれ得るため、再送時にも落とします。
  /// `x-forwarded-host` と `x-forwarded-proto` を持つ要求は
  /// [_hostValidationMiddleware] が拒否するため、この 2 つは主に保存済みの
  /// 要求の再送で効きます。
  static const Set<String> _untrustedForwardingHeaders = {
    'forwarded',
    'x-forwarded-for',
    'x-forwarded-host',
    'x-forwarded-proto',
    'x-forwarded-port',
    'x-forwarded-prefix',
    'x-real-ip',
    'x-client-ip',
    'true-client-ip',
    'cf-connecting-ip',
    'x-original-url',
    'x-rewrite-url',
  };

  /// 上流へ転送するヘッダかどうかを返します。
  ///
  /// hop-by-hop ヘッダ、proxy が値を決めるヘッダ（`Host`、`Cookie`、
  /// `Accept-Encoding`）、および [_untrustedForwardingHeaders] は転送しません。
  ///
  /// [key] 判定するヘッダ名。
  /// [connectionSpecificHeaders] `Connection` が指名するヘッダ名の一覧。
  /// [dropContentLength] `Content-Length` を落とす場合は `true`。
  /// [dropCredentialHeaders] 資格情報と要求元を伝えるヘッダを落とす場合は
  ///   `true`。設定済み origin 以外へ中継するときに使います。
  ///
  /// Returns: 転送する場合は `true`。
  bool _shouldForwardUpstreamHeader(
    String key, {
    required Set<String> connectionSpecificHeaders,
    bool dropContentLength = false,
    bool dropCredentialHeaders = false,
  }) {
    final lowerKey = key.toLowerCase();
    if (_isHopByHopHeader(key) ||
        connectionSpecificHeaders.contains(lowerKey)) {
      return false;
    }

    if (lowerKey == 'accept-encoding' ||
        lowerKey == 'host' ||
        lowerKey == 'cookie') {
      return false;
    }

    // 要求元や元の URL を名乗るヘッダは、WebView のページが自由に付けられる。
    // 上流がこれを信じてアクセス制御や URL の組み立てに使わないよう落とす
    if (_untrustedForwardingHeaders.contains(lowerKey)) {
      return false;
    }

    // 設定済み origin 向けの資格情報を第三者へ渡さない。`Origin` と `Referer`
    // は proxy の loopback URL を指すだけで、中継先には意味を持たない。
    if (dropCredentialHeaders &&
        (lowerKey == 'authorization' ||
            lowerKey == 'origin' ||
            lowerKey == 'referer')) {
      return false;
    }

    if (dropContentLength && lowerKey == 'content-length') {
      return false;
    }

    return true;
  }

  /// 上流レスポンスヘッダをクライアント返却/キャッシュ向けにサニタイズします。
  ///
  /// `transfer-encoding: chunked` 等をそのまま転送すると、shelf 側の実際の
  /// ボディエンコード（content-length 付き等）と矛盾してクライアントが
  /// デコードエラー（FormatException）を起こすことがあります。
  Map<String, String> _sanitizeResponseHeaders(Map<String, String> headers) {
    final sanitized = Map<String, String>.from(headers);

    const hopByHop = {
      'connection',
      'upgrade',
      'proxy-authenticate',
      'proxy-authorization',
      'te',
      'trailers',
      'transfer-encoding',
      'keep-alive',
    };
    sanitized.removeWhere((key, _) => hopByHop.contains(key.toLowerCase()));

    // shelf がボディ長/転送方式を決めるため、上流由来の値は捨てる
    sanitized.removeWhere((key, _) => key.toLowerCase() == 'content-length');

    return sanitized;
  }

  /// `Set-Cookie` を 1 件ずつ別の行で返すためのヘッダを組み立てます。
  ///
  /// 上流の応答ヘッダは `Set-Cookie` を `, ` で 1 行へ連結して持ちますが、
  /// ブラウザは 1 行の `Set-Cookie` から先頭の Cookie しか受け取りません。
  /// 連結した値を取り除き、元の値の一覧を複数行として渡します。
  ///
  /// [headers] `Set-Cookie` を連結して持つ応答ヘッダ。
  /// [setCookieHeaders] 上流が返した `Set-Cookie` の値の一覧。
  ///
  /// Returns: shelf の応答へ渡すヘッダ。`Set-Cookie` は値の一覧になります。
  Map<String, Object> _withSeparateSetCookieHeaders(
    Map<String, String> headers,
    List<String> setCookieHeaders,
  ) {
    final result = <String, Object>{
      for (final entry in headers.entries)
        if (entry.key.toLowerCase() != 'set-cookie') entry.key: entry.value,
    };
    if (setCookieHeaders.isNotEmpty) {
      result['set-cookie'] = List<String>.of(setCookieHeaders);
    }
    return result;
  }

  /// `Set-Cookie` と `Set-Cookie2` を取り除いたヘッダを返します。
  ///
  /// キャッシュから返す応答に使います。保存した時点の Cookie を返すと、
  /// その後に上流が更新したセッションなどを古い値で上書きするためです。
  /// 0.26.0 からは保存するときにも除きますが、0.25.0 以前に保存した記録には
  /// 残っているため、返すときにも除きます。
  ///
  /// [headers] キャッシュに保存したヘッダ。
  ///
  /// Returns: `Set-Cookie` と `Set-Cookie2` を除いたヘッダ。
  Map<String, String> _withoutSetCookieHeaders(Map<String, String> headers) {
    return {
      for (final entry in headers.entries)
        if (!_isSetCookieHeaderName(entry.key)) entry.key: entry.value,
    };
  }

  /// ヘッダ名を大文字小文字を無視して取得します。
  String? _getHeaderValueIgnoreCase(Map<String, String> headers, String name) {
    final lowerName = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lowerName) {
        return entry.value;
      }
    }
    return null;
  }

  /// ヘッダ名を大文字小文字を無視して置き換えます。
  Map<String, String> _putHeaderValueIgnoreCase(
    Map<String, String> headers,
    String name,
    String value,
  ) {
    final updated = Map<String, String>.from(headers);
    final lowerName = name.toLowerCase();
    updated.removeWhere((key, _) => key.toLowerCase() == lowerName);
    updated[name] = value;
    return updated;
  }

  /// 上流 3xx レスポンスを解決し、必要に応じて proxy 応答へ変換します。
  shelf.Response? _tryBuildHandledRedirectResponse({
    required shelf.Request request,
    required Uri upstreamRequestUri,
    required int statusCode,
    required Map<String, String> headers,
    List<String> setCookieHeaders = const <String>[],
    required List<int> bodyBytes,
  }) {
    if (!_isRedirectStatusCode(statusCode)) {
      return null;
    }

    final locationHeader = _getHeaderValueIgnoreCase(headers, 'location');
    if (locationHeader == null || locationHeader.trim().isEmpty) {
      return null;
    }

    final recommendation = _recommendWebViewNavigation(
      targetUrl: locationHeader,
      sourceUrl: upstreamRequestUri.toString(),
      allowInPlace: false,
    );

    switch (recommendation.action) {
      case ProxyWebViewNavigationAction.allow:
      case ProxyWebViewNavigationAction.cancel:
        return null;
      case ProxyWebViewNavigationAction.loadProxyUrl:
        final webViewUri = recommendation.webViewUri;
        if (webViewUri == null) {
          return null;
        }
        _emitRedirectHandledEvent(
          request: request,
          upstreamRequestUri: upstreamRequestUri,
          statusCode: statusCode,
          locationHeader: locationHeader,
          recommendation: recommendation,
        );
        return shelf.Response(
          statusCode,
          body: Uint8List.fromList(bodyBytes),
          headers: _withSeparateSetCookieHeaders(
            _putHeaderValueIgnoreCase(
              headers,
              'location',
              webViewUri.toString(),
            ),
            setCookieHeaders,
          ),
        );
      case ProxyWebViewNavigationAction.launchExternal:
        _emitRedirectHandledEvent(
          request: request,
          upstreamRequestUri: upstreamRequestUri,
          statusCode: statusCode,
          locationHeader: locationHeader,
          recommendation: recommendation,
        );
        return shelf.Response(
          HttpStatus.noContent,
          headers: {
            'Cache-Control': 'no-store',
            'X-Proxy-Redirect': 'external',
            'X-Proxy-Redirect-Action':
                ProxyWebViewNavigationAction.launchExternal.name,
          },
        );
    }
  }

  /// 解決済み redirect を app 側へ通知します。
  ///
  /// URL の項目は [_eventUrl] を通し、設定に応じてクエリとフラグメントを
  /// 取り除きます。ただし `externalUrl` は、外部起動では WebView へ 204 だけを
  /// 返しアプリが起動先を知る唯一の値となるため、設定によらずクエリを含む
  /// 完全な URL を載せます。アプリはこの値をログへ出さないでください。
  ///
  /// [request] WebView から受けた要求。
  /// [upstreamRequestUri] redirect を返した上流の要求先。
  /// [statusCode] 上流が返した redirect のステータス。
  /// [locationHeader] 上流が返した `Location` の値。
  /// [recommendation] redirect 先の解決結果。
  void _emitRedirectHandledEvent({
    required shelf.Request request,
    required Uri upstreamRequestUri,
    required int statusCode,
    required String locationHeader,
    required ProxyWebViewNavigationRecommendation recommendation,
  }) {
    _emitEvent(ProxyEventType.redirectHandled, request.url.toString(), {
      'method': request.method,
      'proxyRequestUrl': _eventUrl(request.requestedUri.toString()),
      'sourceUpstreamUrl': _eventUrl(upstreamRequestUri.toString()),
      'redirectStatusCode': statusCode,
      'locationHeader': _eventUrl(locationHeader),
      'redirectAction': recommendation.action.name,
      'normalizedTargetUrl': _eventUrlOrNull(
          recommendation.resolution.normalizedTargetUri?.toString()),
      'resolvedUpstreamUrl':
          _eventUrlOrNull(recommendation.resolution.upstreamUri?.toString()),
      'resolvedProxyUrl':
          _eventUrlOrNull(recommendation.webViewUri?.toString()),
      // 外部起動では WebView へ 204 だけを返すため、アプリが起動先を知る
      // 唯一の値として、設定によらず完全な URL を載せる
      'externalUrl': recommendation.externalUri?.toString(),
      'navigationDisposition': recommendation.resolution.disposition.name,
      'navigationReason': recommendation.resolution.reason.name,
      'usedSourceUrl': recommendation.resolution.usedSourceUrl,
      'usedLoopbackAlias': recommendation.resolution.usedLoopbackAlias,
      'isStaticResource': recommendation.resolution.isStaticResource,
    });
  }

  /// 上流レスポンスの `Set-Cookie` を Cookie Box に保存します。
  ///
  /// 保存する前に受け入れ規則（`Domain`、中継先、`Secure`、名前の接頭辞、
  /// `Secure` の Cookie の上書き。doc/specs.ja.md 【4】Cookie 評価基準）で
  /// 確かめ、外れたものは保存しません。パースや保存に失敗した場合と、
  /// 保存領域が使えない場合も、リクエスト処理全体は継続します。
  ///
  /// 保存しなかったことは `errorOccurred`（`operation: cookieSave`）で知らせます。
  /// 例外の文言には `Set-Cookie` の値（セッション識別子など）が含まれ得るため、
  /// 受け入れ規則で保存しなかった場合は `reason` に拒否理由を、`cookieName`
  /// に Cookie 名を載せ、それ以外の失敗は `error` に例外の型名だけを、
  /// `reason` に失敗の区分を載せます。どちらも Cookie の値は載せません。
  ///
  /// [requestUri] Cookie を受け取った上流の要求先。
  /// [setCookieHeaders] 上流が返した `Set-Cookie` の値の一覧。
  /// [fromMirroredOrigin] 設定済み origin 以外（中継先）の応答の場合は `true`。
  ///   `true` の場合、設定済み origin のホストへ送られる範囲の Cookie を
  ///   保存しません。
  /// [skipReason] 指定した場合、`Set-Cookie` を 1 件保存する前に呼び出し、
  ///   `null` 以外を返したら保存せず、その値を `reason` に、Cookie 名を
  ///   `cookieName` に載せて知らせます。保存してよいかを 1 件ごとに判定し
  ///   直す場合に使います。
  /// [abort] 指定した場合、`Set-Cookie` を 1 件保存する前に呼び出し、
  ///   `true` を返したら残りを保存せず、知らせもせずに打ち切ります。
  ///   停止が始まった後に、閉じた保存領域を開き直して書かないために使います。
  ///
  /// Returns: すべての `Set-Cookie` を処理し終えるか、打ち切ると完了する
  ///   Future。
  Future<void> _storeResponseCookies({
    required Uri requestUri,
    required List<String> setCookieHeaders,
    required bool fromMirroredOrigin,
    String? Function()? skipReason,
    bool Function()? abort,
  }) async {
    if (setCookieHeaders.isEmpty) {
      return;
    }

    final eventUrl = requestUri.toString();
    if (abort?.call() ?? false) {
      return;
    }
    final initialSkipReason = skipReason?.call();
    if (initialSkipReason != null) {
      // 保存しない場合は、保存領域を開かずに知らせる
      _emitSkippedCookieSaves(eventUrl, setCookieHeaders, initialSkipReason);
      return;
    }
    try {
      await _ensureCookieStorageInitialized();
    } catch (e) {
      // 保存領域が使えなくても、上流から受け取れた応答は返す
      _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
        'operation': 'cookieSave',
        'error': e.runtimeType.toString(),
        'reason': storageFailureEventReason,
      });
      return;
    }

    final now = DateTime.now();
    final isInsecureResponse = requestUri.scheme.toLowerCase() != 'https';
    final configuredOriginHost = _configuredOriginUri?.host;
    for (final setCookieHeader in setCookieHeaders) {
      if (abort?.call() ?? false) {
        return;
      }
      // 前の Cookie を保存する間に Cookie Jar が作り直された場合は、残りを
      // 保存しない
      final reason = skipReason?.call();
      if (reason != null) {
        _emitSkippedCookieSaves(eventUrl, [setCookieHeader], reason);
        continue;
      }
      try {
        final cookieRecord = CookieRecord.fromSetCookieHeader(
          setCookieHeader: setCookieHeader,
          requestUri: requestUri,
          receivedAt: now,
          applyAcceptanceRules: true,
          fromMirroredOrigin: fromMirroredOrigin,
          configuredOriginHost: configuredOriginHost,
        );
        await _persistCookieRecord(
          cookieRecord,
          now: now,
          fromInsecureResponse: isInsecureResponse,
        );
      } on CookieRejectedException catch (e) {
        _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
          'operation': 'cookieSave',
          'reason': e.reason.code,
          'cookieName': e.cookieName,
        });
      } catch (e) {
        _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
          'operation': 'cookieSave',
          'error': e.runtimeType.toString(),
          'reason': cookieSaveFailureReason(e),
        });
      }
    }
  }

  /// 保存しなかった `Set-Cookie` を、1 件ずつ `errorOccurred`
  /// （`operation: cookieSave`）で知らせます。
  ///
  /// Cookie の値は載せず、名前だけを `cookieName` に載せます。
  ///
  /// [eventUrl] イベントに載せる要求先。
  /// [setCookieHeaders] 保存しなかった `Set-Cookie` の値の一覧。
  /// [reason] 保存しなかった理由の区分。
  void _emitSkippedCookieSaves(
    String eventUrl,
    List<String> setCookieHeaders,
    String reason,
  ) {
    for (final setCookieHeader in setCookieHeaders) {
      // 値を解釈せずに、最初の `;` より前の `=` より前を名前とみなす
      final nameValue = setCookieHeader.split(';').first;
      final separator = nameValue.indexOf('=');
      _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
        'operation': 'cookieSave',
        'reason': reason,
        'cookieName':
            separator < 0 ? '' : nameValue.substring(0, separator).trim(),
      });
    }
  }

  /// 指定 URI に対して送信可能な Cookie レコード一覧を返します。
  ///
  /// [uri] は送信対象 URI です。
  /// 戻り値は送信順序に並んだ Cookie レコード一覧です。
  Future<List<CookieRecord>> _getCookieRecordsForUri(Uri uri) async {
    await _ensureCookieStorageInitialized();

    final now = DateTime.now().toUtc();
    final expiredKeys = <dynamic>[];
    final cookieRecords = <CookieRecord>[];

    for (final key in _cookieBox!.keys) {
      final data = _cookieBox!.get(key) as Map?;
      if (data == null) {
        continue;
      }

      final cookieRecord = CookieRecord.fromMap(data);
      if (cookieRecord.isExpiredAt(now)) {
        expiredKeys.add(key);
        continue;
      }

      if (cookieRecord.matchesUri(uri, at: now)) {
        cookieRecords.add(cookieRecord);
      }
    }

    for (final key in expiredKeys) {
      await _cookieBox!.delete(key);
    }

    cookieRecords.sort(CookieRecord.compareForRequest);
    return cookieRecords;
  }

  /// 指定 URI 向けの Cookie ヘッダ値を内部生成します。
  ///
  /// [uri] は送信対象 URI です。
  /// 戻り値は該当 Cookie がある場合の `Cookie` ヘッダ値です。
  Future<String?> _buildCookieHeaderForUri(Uri uri) async {
    final cookieRecords = await _getCookieRecordsForUri(uri);
    return buildCookieHeaderForUri(cookieRecords, uri,
        at: DateTime.now().toUtc());
  }

  /// Cookie レコード一覧を永続化します。
  ///
  /// [cookieRecords] は保存対象の Cookie レコード一覧です。
  /// [now] は期限切れ判定に使用する日時です。
  Future<void> _persistCookieRecords(
    Iterable<CookieRecord> cookieRecords, {
    required DateTime now,
  }) async {
    for (final cookieRecord in cookieRecords) {
      await _persistCookieRecord(cookieRecord, now: now);
    }
  }

  /// Cookie レコードを 1 件永続化します。
  ///
  /// 期限切れのレコードは、同じキーの保存済み Cookie を削除します。
  ///
  /// [cookieRecord] は保存対象の Cookie レコードです。
  /// [now] は期限切れ判定に使用する日時です。
  /// [fromInsecureResponse] `https` 以外の上流応答から受け取った場合は `true`。
  ///   `true` の場合、[_hasShadowedSecureCookie] に当たる `Secure` の Cookie
  ///   があれば、保存も削除もしません（RFC 6265bis 5.7）。
  ///
  /// Throws:
  ///   CookieRejectedException: [fromInsecureResponse] が `true` で、
  ///     `Secure` の Cookie を上書き・削除するか影で覆おうとした場合
  ///     （`secureOverwrite`）。
  Future<void> _persistCookieRecord(
    CookieRecord cookieRecord, {
    required DateTime now,
    bool fromInsecureResponse = false,
  }) async {
    final cookieBox = await _ensureCookieStorageInitialized();
    if (fromInsecureResponse &&
        _hasShadowedSecureCookie(cookieBox, cookieRecord, now)) {
      throw CookieRejectedException(
        CookieRejectionReason.secureOverwrite,
        cookieRecord.name,
      );
    }
    if (cookieRecord.isExpiredAt(now)) {
      await cookieBox.delete(cookieRecord.storageKey);
      return;
    }

    await cookieBox.put(cookieRecord.storageKey, cookieRecord.toMap());
  }

  /// `https` 以外の応答の [cookieRecord] が覆う、期限内の `Secure` の Cookie が
  /// 保存されているかどうかを返します（RFC 6265bis 5.7）。
  ///
  /// 条件は [CookieRecord.isSecureShadowedBy] です（名前が等しい、`Secure` で
  /// 期限内、ドメインのどちらかがもう一方に domain-match する、
  /// [cookieRecord] のパスが保存済みの Cookie のパスに path-match する）。
  /// Cookie Box をすべて走査するため、`https` 以外の応答の Cookie を
  /// 保存するときだけ呼びます。
  ///
  /// [cookieBox] Cookie Box。
  /// [cookieRecord] 保存しようとしている Cookie。
  /// [now] 期限切れ判定に使用する日時。
  ///
  /// Returns: 該当する Cookie があれば `true`。
  bool _hasShadowedSecureCookie(
    Box cookieBox,
    CookieRecord cookieRecord,
    DateTime now,
  ) {
    for (final data in cookieBox.values) {
      // 名前の違うものは、レコードへ変換せずに飛ばす
      if (data is! Map || data['name'] != cookieRecord.name) {
        continue;
      }
      if (CookieRecord.fromMap(data)
          .isSecureShadowedBy(cookieRecord, at: now)) {
        return true;
      }
    }
    return false;
  }

  /// レスポンスをキャッシュに保存します（バイト配列版）。
  ///
  /// 保存するヘッダからは `Set-Cookie` と `Set-Cookie2` を除きます。
  /// セッションを端末へ残さないためです。WebView へ返す応答は変えません。
  ///
  /// 利用者ごとの応答（[_isUserScopedResponse]）は、
  /// [ProxyConfig.cacheUserScopedResponses] が `false` なら保存しません
  /// （[_shouldPersistResponse]）。[ProxyConfig.queueOwnerResolver] があり、
  /// 取得前の持ち主（[cacheOwner]）を持ち主のタグ（[cacheOwnerTagField]）
  /// として付けて保存します。持ち主がまだ無い場合は [_noOwnerCacheTag] を
  /// 付けます。取得している間にログインが
  /// 始まった場合や持ち主が変わった場合は、どちらの利用者の応答か
  /// 決められないため保存せず、[ProxyEventType.cacheSkipped]
  /// （`reason: ownerChanged`）を発行します。
  ///
  /// [cacheKey] キャッシュキー。
  /// [statusCode] 上流レスポンスのステータスコード。
  /// [headers] 上流レスポンスのヘッダ。
  /// [bodyBytes] レスポンスボディのバイト配列。
  /// [allowNoStore] `Cache-Control: no-store` を無視して保存する場合は `true`。
  ///   [ProxyConfig.forceCachePaths] に一致し、かつ安全側の除外条件に
  ///   該当しない場合にのみ指定します。
  /// [eventUrl] 保存を見送ったときのイベントに載せる URL。
  /// [sentAuthorization] 上流へ `Authorization` ヘッダを送った場合は `true`。
  /// [sentCookies] 上流へ `Cookie` ヘッダを送った場合は `true`。
  /// [cacheOwner] 上流へ送る前に [_captureCacheOwner] で控えた持ち主。
  ///   `null` の場合は持ち主のタグを付けません。
  ///
  /// 本文だけで [ProxyConfig.cacheMaxSize] を超える応答は保存しません。
  /// 保存した後に合計が上限を超えた場合は、[_evictCacheOverLimit] で
  /// 保存した日時の古いものから削除します。
  ///
  /// 応答キャッシュを開いている間は、応答を遅らせないよう待たずに返り、
  /// 開き終わってから裏で保存します（[_deferCacheWrite]）。
  Future<void> _cacheResponseBytes(
    String cacheKey,
    int statusCode,
    Map<String, String> headers,
    List<int> bodyBytes, {
    bool allowNoStore = false,
    String eventUrl = '',
    bool sentAuthorization = false,
    bool sentCookies = false,
    _CacheOwnerSnapshot? cacheOwner,
  }) async {
    final sanitizedHeaders = _sanitizeResponseHeaders(headers);
    if (!_shouldPersistResponse(
      statusCode,
      sanitizedHeaders,
      allowNoStore: allowNoStore,
      sentAuthorization: sentAuthorization,
      sentCookies: sentCookies,
      eventUrl: eventUrl,
    )) {
      return;
    }

    // 利用者ごとの応答は、取得前の持ち主に結び付ける
    String? ownerTag;
    if (cacheOwner != null &&
        _config?.queueOwnerResolver != null &&
        _isUserScopedResponse(
          responseHeaders: sanitizedHeaders,
          sentAuthorization: sentAuthorization,
          sentCookies: sentCookies,
        )) {
      if (_hasCacheOwnerChangedSince(cacheOwner)) {
        // 送った Cookie と持ち主が別の利用者になり得るため保存しない
        _emitEvent(ProxyEventType.cacheSkipped, eventUrl, {
          'reason': 'ownerChanged',
        });
        return;
      }
      // 持ち主がまだ無い間の応答も、その間だけ返せるよう印を付ける
      ownerTag = cacheOwner.owner ?? _noOwnerCacheTag;
    }

    final maxSize = _config?.cacheMaxSize ?? 0;
    if (maxSize > 0 && bodyBytes.length > maxSize) {
      // 保存しても上限の処理ですぐ消え、他の記録まで追い出すため保存しない
      _emitEvent(ProxyEventType.cacheSkipped, eventUrl, {
        'reason': 'cacheMaxSize',
      });
      return;
    }

    // セッションを端末へ残さない。キャッシュから返すときも Set-Cookie は
    // 返さないため、保存しておく理由が無い
    final storedHeaders = <String, String>{
      for (final entry in sanitizedHeaders.entries)
        if (!_isSetCookieHeaderName(entry.key)) entry.key: entry.value,
    };

    final contentType =
        sanitizedHeaders['content-type'] ?? 'application/octet-stream';
    final data = {
      'statusCode': statusCode,
      'headers': storedHeaders,
      // バイナリも含めてそのまま保存（UTF-8変換は高コストで破損も起こし得る）
      'body': Uint8List.fromList(bodyBytes),
      'createdAt': DateTime.now().toIso8601String(),
      'expiresAt': _calculateExpirationFromHeaders(
        sanitizedHeaders,
        contentType,
        ignoreUpstreamFreshness: allowNoStore,
      ).toIso8601String(),
      'contentType': contentType,
      'sizeBytes': bodyBytes.length,
      if (ownerTag != null) cacheOwnerTagField: ownerTag,
    };

    if (_cacheOpening != null && !_cacheOpeningDone) {
      // 開き終わるのを待つと応答が遅れるため、開き終わってから裏で保存する
      _deferCacheWrite(
        cacheKey,
        data,
        sizeBytes: bodyBytes.length,
        eventUrl: eventUrl,
        cacheOwner: ownerTag != null ? cacheOwner : null,
      );
      return;
    }

    // 保存を待つ同じキーの応答はこの応答より古いため、後から上書きしないよう外す
    _removePendingCacheWrite(cacheKey);
    await _cacheWriteLock.synchronized(
      () => _writeCacheRecord(cacheKey, data, sizeBytes: bodyBytes.length),
    );
  }

  /// 組み立てた記録を応答キャッシュへ書き込み、上限を超えた分を削除します。
  ///
  /// [_cacheWriteLock] の中で呼びます。応答キャッシュが無い場合は何も
  /// しません。閉じた Box への書き込みは失敗させ、呼び出し側でイベントに
  /// します。
  ///
  /// [cacheKey] キャッシュキー。
  /// [data] 保存する記録。
  /// [sizeBytes] 本文の大きさ（バイト）。
  Future<void> _writeCacheRecord(
    String cacheKey,
    Map<String, Object> data, {
    required int sizeBytes,
  }) async {
    final store = _cacheStore;
    if (store == null) {
      return;
    }

    final previous = store.isOpen ? store.metadata(cacheKey) : null;
    await store.put(cacheKey, data);
    final knownTotal = _cacheTotalBytes;
    if (knownTotal != null) {
      final previousSize =
          previous != null ? (previous['sizeBytes'] as int? ?? 0) : 0;
      _cacheTotalBytes = knownTotal - previousSize + sizeBytes;
    }

    await _evictCacheOverLimit(protectedKey: cacheKey);
  }

  /// 応答キャッシュを開いている間に届いた応答を、開き終わってから保存する
  /// よう預けます。
  ///
  /// 同じキーの応答を預けていれば、新しい方に置き換えます。預けた本文の
  /// 合計が [_maxPendingCacheWriteBytes] を超える場合は預けず、
  /// [ProxyEventType.cacheSkipped]（`reason: cacheOpening`）を発行します。
  ///
  /// [cacheKey] キャッシュキー。
  /// [data] 保存する記録。
  /// [sizeBytes] 本文の大きさ（バイト）。
  /// [eventUrl] 保存を見送ったときのイベントに載せる URL。
  /// [cacheOwner] 利用者ごとの応答の場合は、上流へ送る前の持ち主の控え。
  ///   利用者ごとでない応答は `null`。
  void _deferCacheWrite(
    String cacheKey,
    Map<String, Object> data, {
    required int sizeBytes,
    required String eventUrl,
    required _CacheOwnerSnapshot? cacheOwner,
  }) {
    final opening = _cacheOpening;
    if (opening == null) {
      // 呼び出し側で確かめているため通らないが、預けた後に保存する処理が
      // 無いまま残さないよう防ぐ
      return;
    }
    // 同じキーの古い応答は、新しい応答が上限を超えて預けられない場合も
    // 保存しない（古い内容を新しい内容の代わりに残さない）
    _removePendingCacheWrite(cacheKey);
    if (_pendingCacheWriteBytes + sizeBytes > _maxPendingCacheWriteBytes) {
      // 本文をメモリに溜めすぎないよう、上限を超える分は保存しない
      _emitEvent(ProxyEventType.cacheSkipped, eventUrl, {
        'reason': 'cacheOpening',
      });
      return;
    }
    _pendingCacheWrites[cacheKey] = (
      data: data,
      sizeBytes: sizeBytes,
      eventUrl: eventUrl,
      cacheOwner: cacheOwner,
    );
    _pendingCacheWriteBytes += sizeBytes;
    _pendingCacheFlush ??=
        _flushPendingCacheWrites(_cacheOpeningGeneration, opening);
  }

  /// 保存を待つ応答のうち、[cacheKey] のものを外します。
  ///
  /// [cacheKey] キャッシュキー。
  void _removePendingCacheWrite(String cacheKey) {
    final removed = _pendingCacheWrites.remove(cacheKey);
    if (removed != null) {
      _pendingCacheWriteBytes -= removed.sizeBytes;
    }
  }

  /// 保存を待つ応答を、知らせずにすべて捨てます。
  void _discardPendingCacheWrites() {
    _pendingCacheWrites.clear();
    _pendingCacheWriteBytes = 0;
  }

  /// 応答キャッシュを開き終わるのを待ち、保存を待つ応答を保存します。
  ///
  /// 1 件ずつ [_cacheWriteLock] を取って保存します。開き終わった後に届いた
  /// 応答の保存が、預けた応答をすべて保存し終わるまで待たされないように
  /// するためです。開き終わった後に同じキーの応答を保存する場合は、先に
  /// 預けた応答を外すため（[_cacheResponseBytes]）、古い応答で上書きしません。
  ///
  /// キャッシュの API と [cacheReady] は、この処理が終わるのを待ちます
  /// （[_waitForCacheOpeningAndPendingWrites]）。そのため `clearCache()` と
  /// `clearCacheForUrl()` が消した後に、預けた応答を書き戻すことはありません。
  /// 起動し直した場合、停止を始めた場合、開けなかった場合は、知らせずに
  /// 捨てます。利用者ごとの応答で、預けた後にログインが始まったか持ち主が
  /// 変わった場合は保存せず、[ProxyEventType.cacheSkipped]
  /// （`reason: ownerChanged`）を発行します。例外は送出しません。
  ///
  /// [generation] 預けたときの [_cacheOpeningGeneration]。
  /// [opening] 預けたときの応答キャッシュを開く処理。
  Future<void> _flushPendingCacheWrites(
    int generation,
    Future<void> opening,
  ) async {
    try {
      await opening;
      await _storageTestHooks?.beforePendingCacheWritesStored?.call();
      while (true) {
        final stored = await _cacheWriteLock.synchronized(() async {
          // 停止や起動し直しで捨てた後に、次の起動の応答へ手を付けない
          if (generation != _cacheOpeningGeneration ||
              _pendingCacheWrites.isEmpty) {
            return false;
          }
          final store = _cacheStore;
          if (_shouldStopCacheOpening || store == null || !store.isOpen) {
            // 閉じ始めた Box や開けなかった場合は、書き込まずに捨てる
            _discardPendingCacheWrites();
            return false;
          }
          final cacheKey = _pendingCacheWrites.keys.first;
          final write = _pendingCacheWrites[cacheKey]!;
          _removePendingCacheWrite(cacheKey);
          final cacheOwner = write.cacheOwner;
          if (cacheOwner != null && _hasCacheOwnerChangedSince(cacheOwner)) {
            // 待っている間に、送った Cookie と持ち主が別の利用者になり得た
            _emitEvent(ProxyEventType.cacheSkipped, write.eventUrl, {
              'reason': 'ownerChanged',
            });
            return true;
          }
          try {
            await _writeCacheRecord(
              cacheKey,
              write.data,
              sizeBytes: write.sizeBytes,
            );
          } catch (e) {
            // 例外の文言には URL が含まれ得るため、型名と区分だけを載せる
            _emitEvent(ProxyEventType.errorOccurred, write.eventUrl, {
              'phase': 'cacheResponse',
              'error': e.runtimeType.toString(),
              'reason': storageFailureEventReason,
            });
          }
          return true;
        });
        if (!stored) {
          return;
        }
      }
    } finally {
      if (generation == _cacheOpeningGeneration) {
        _pendingCacheFlush = null;
      }
    }
  }

  /// 応答キャッシュの本文の大きさの合計を返します。
  ///
  /// 控えた値が無い場合は全件を数え直して控えます。[_cacheWriteLock] の中で
  /// 呼びます。
  ///
  /// [store] 応答キャッシュ。
  ///
  /// Returns: 本文の大きさ（`sizeBytes`）の合計。
  int _resolveCacheTotalBytes(ResponseCacheStore store) {
    final known = _cacheTotalBytes;
    if (known != null) {
      return known;
    }

    var total = 0;
    for (final key in store.keys) {
      final entry = store.metadata(key as Object);
      if (entry != null) {
        total += entry['sizeBytes'] as int? ?? 0;
      }
    }
    _cacheTotalBytes = total;
    return total;
  }

  /// 応答キャッシュの合計が [ProxyConfig.cacheMaxSize] を超えていれば、
  /// 保存した日時（`createdAt`）の古いものから削除します。
  ///
  /// [_cacheWriteLock] の中で呼びます。削除は上限ちょうどではなく、上限の
  /// [_cacheEvictionTargetRatio] まで下げます。上限に張り付いたまま保存の
  /// たびに削除が起きないようにするためです。
  ///
  /// 読むたびに記録を書き直すと本文ごと書き込むことになるため、最後に
  /// 使った日時ではなく保存した日時で順を決めます。同じ日時はキーの順です。
  /// 削除した場合は [ProxyEventType.cacheEvicted] を発行します。
  ///
  /// [protectedKey] 削除しない記録のキー。いま保存した記録を指定します。
  Future<void> _evictCacheOverLimit({String? protectedKey}) async {
    final store = _cacheStore;
    final maxSize = _config?.cacheMaxSize ?? 0;
    if (store == null || !store.isOpen || maxSize <= 0) {
      return;
    }

    if (_resolveCacheTotalBytes(store) <= maxSize) {
      return;
    }

    // 控えの合計に頼らず、並べる記録と同じ走査で数え直す
    var total = 0;
    final entries = <({String key, DateTime createdAt, int size})>[];
    for (final key in store.keys) {
      final entry = store.metadata(key as Object);
      if (entry == null) {
        continue;
      }
      final size = entry['sizeBytes'] as int? ?? 0;
      total += size;
      final keyString = key.toString();
      if (keyString == protectedKey) {
        continue;
      }
      entries.add((
        key: keyString,
        // 保存日時を読めない記録は最も古いものとして先に削除する
        createdAt: DateTime.tryParse(entry['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        size: size,
      ));
    }
    entries.sort((a, b) {
      final byTime = a.createdAt.compareTo(b.createdAt);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });

    final target = (maxSize * _cacheEvictionTargetRatio).floor();
    final evictedKeys = <String>[];
    var evictedBytes = 0;
    for (final entry in entries) {
      if (total <= target) {
        break;
      }
      evictedKeys.add(entry.key);
      evictedBytes += entry.size;
      total -= entry.size;
    }
    if (evictedKeys.isEmpty) {
      _cacheTotalBytes = total;
      return;
    }

    // 追い出しは保存のたびに起こり得るため圧縮しない。平文の場合も、消した
    // 記録は Hive の既定の自動圧縮までファイルに残り得る
    await store.deleteAll(evictedKeys);
    _cacheTotalBytes = total;
    _emitEvent(ProxyEventType.cacheEvicted, '', {
      'reason': 'cacheMaxSize',
      'evictedCount': evictedKeys.length,
      'evictedBytes': evictedBytes,
    });
  }

  /// ヘッダからキャッシュ有効期限を算出します。
  ///
  /// [headers] サニタイズ済みの上流レスポンスヘッダ。
  /// [contentType] レスポンスの Content-Type。
  /// [ignoreUpstreamFreshness] 上流の鮮度指示を使わない場合は `true`。
  ///   `no-store` を無視して保存する応答は `no-store, max-age=0` のように
  ///   保存させない意図の指示を伴うことが多く、そのまま採用すると保存直後に
  ///   stale となり、オフラインで使える期間が stale 期間だけになります。
  ///   保存可否を設定側で上書きした以上、有効期限も設定側の TTL に従います。
  ///
  /// Returns: キャッシュ有効期限の日時。
  DateTime _calculateExpirationFromHeaders(
      Map<String, String> headers, String contentType,
      {bool ignoreUpstreamFreshness = false}) {
    final now = DateTime.now();

    if (!ignoreUpstreamFreshness) {
      final cacheControl = headers['cache-control'];

      final sMaxAge = _extractCacheControlSeconds(cacheControl, 's-maxage');
      if (sMaxAge != null) {
        return now.add(Duration(seconds: sMaxAge));
      }

      final maxAge = _extractCacheControlSeconds(cacheControl, 'max-age');
      if (maxAge != null) {
        return now.add(Duration(seconds: maxAge));
      }

      final expiresHeader = headers['expires'];
      if (expiresHeader != null) {
        // `Expires: 0` のように日時として解釈できない値を返すサーバがあるため、
        // 解析に失敗しても保存処理を中断せず既定 TTL へ委ねる。
        // ここで例外が伝播すると、上流が返した 200 が転送失敗として扱われる。
        final expiresAt = _tryParseHttpDate(expiresHeader);
        if (expiresAt != null) {
          return expiresAt.isAfter(now) ? expiresAt : now;
        }
      }
    }

    // デフォルトTTLを使用
    final ttl = _resolveContentTypeDurationSeconds(
      _config?.cacheTtl,
      contentType,
      3600,
    );
    return now.add(Duration(seconds: ttl));
  }

  /// キャッシュ保存可否を判定します。
  ///
  /// 利用者ごとの応答（[_isUserScopedResponse]）は、
  /// [ProxyConfig.cacheUserScopedResponses] が `false` なら保存せず、
  /// [ProxyEventType.cacheSkipped]（`reason: userScoped`）を発行します。
  /// ステータスや `no-store` で保存しない応答では発行しません。
  ///
  /// [statusCode] 上流レスポンスのステータスコード。
  /// [headers] サニタイズ済みの上流レスポンスヘッダ。
  /// [allowNoStore] `Cache-Control: no-store` を無視する場合は `true`。
  /// [sentAuthorization] 上流へ `Authorization` ヘッダを送った場合は `true`。
  /// [sentCookies] 上流へ `Cookie` ヘッダを送った場合は `true`。
  /// [eventUrl] 保存を見送ったときのイベントに載せる URL。
  ///
  /// Returns: 保存してよい場合は `true`。
  bool _shouldPersistResponse(
    int statusCode,
    Map<String, String> headers, {
    bool allowNoStore = false,
    bool sentAuthorization = false,
    bool sentCookies = false,
    String eventUrl = '',
  }) {
    if (statusCode != HttpStatus.ok) {
      return false;
    }

    // 圧縮を求めた場合、gzip のまま残るのは解凍できなかった本文だけで、
    // 壊れている可能性があるため保存しない
    if (_isUpstreamCompressionEnabled && _isGzipOnlyContentEncoding(headers)) {
      return false;
    }

    if (!allowNoStore) {
      final cacheControl = headers['cache-control']?.toLowerCase();
      if (cacheControl != null && cacheControl.contains('no-store')) {
        return false;
      }
    }

    if (!(_config?.cacheUserScopedResponses ?? true) &&
        _isUserScopedResponse(
          responseHeaders: headers,
          sentAuthorization: sentAuthorization,
          sentCookies: sentCookies,
        )) {
      _emitEvent(ProxyEventType.cacheSkipped, eventUrl, {
        'reason': 'userScoped',
      });
      return false;
    }

    return true;
  }

  /// 応答が利用者ごとのものかどうかを返します。
  ///
  /// 次のどちらかに当てはまる応答は、常に利用者ごとの応答とします。
  ///
  /// * 応答に `Set-Cookie` か `Set-Cookie2` がある
  /// * 応答の `Cache-Control` に `private` がある（`private="Set-Cookie"` の
  ///   ように項目名を伴う指定を含む）
  ///
  /// それ以外で次のどちらかに当てはまる応答も、利用者ごとの応答とします。
  /// ただし、応答の `Cache-Control` に `public` がある場合は、共有して
  /// よいと上流が示しているため、利用者ごとの応答とはしません（RFC 9111
  /// 3.5 を参考に `public` だけを印とします。`s-maxage` と
  /// `must-revalidate` は再検証を前提に共有を許すもので、オフラインでは
  /// 再検証せずに返すこの proxy では前提が成り立たないためです）。
  /// `public` があっても、応答の `Vary` に `Cookie`、`Authorization`、`*` の
  /// いずれかがある場合は、利用者によって内容が変わるため利用者ごとの
  /// 応答とします。
  ///
  /// * 上流へ `Authorization` ヘッダを送った（中継先へは送らないため
  ///   含みません）
  /// * 上流へ `Cookie` ヘッダを送った（Cookie Jar の Cookie と、
  ///   [ProxyConfig.forwardWebViewCookieNames] で許した WebView の Cookie。
  ///   秘密値の Cookie は送らないため含みません）
  ///
  /// [responseHeaders] 上流の応答ヘッダ。
  /// [sentAuthorization] 上流へ `Authorization` ヘッダを送った場合は `true`。
  /// [sentCookies] 上流へ `Cookie` ヘッダを送った場合は `true`。
  ///
  /// Returns: 利用者ごとの応答なら `true`。
  bool _isUserScopedResponse({
    required Map<String, String> responseHeaders,
    required bool sentAuthorization,
    required bool sentCookies,
  }) {
    if (responseHeaders.keys.any(_isSetCookieHeaderName)) {
      return true;
    }
    final directives = _cacheControlDirectiveNames(
      _getHeaderValueIgnoreCase(responseHeaders, 'cache-control'),
    );
    if (directives.contains('private')) {
      return true;
    }
    if (!sentAuthorization && !sentCookies) {
      return false;
    }
    // 認証情報を伴う要求の応答でも、上流が共有を許した応答は共有できる。
    // ただし利用者の資格情報で内容が変わると示す応答は共有しない
    if (_varyNamesCredentials(
      _getHeaderValueIgnoreCase(responseHeaders, 'vary'),
    )) {
      return true;
    }
    return !directives.contains('public');
  }

  /// `Vary` が、利用者の資格情報によって応答が変わることを示すかどうかを
  /// 返します。
  ///
  /// [vary] `Vary` ヘッダの値。無い場合は `null`。
  ///
  /// Returns: `Cookie`、`Authorization`、`*` のいずれかを含む場合は `true`。
  bool _varyNamesCredentials(String? vary) {
    if (vary == null) {
      return false;
    }
    return vary.split(',').map((name) => name.trim().toLowerCase()).any(
          (name) => name == 'cookie' || name == 'authorization' || name == '*',
        );
  }

  /// `Cache-Control` の指示の名前を、小文字にして返します。
  ///
  /// `max-age=60` や `private="Set-Cookie"` のように値を伴う指示は、`=` より
  /// 前の名前だけを返します。
  ///
  /// [cacheControl] `Cache-Control` ヘッダの値。無い場合は `null`。
  ///
  /// Returns: 指示の名前の集合。ヘッダが無い場合は空。
  Set<String> _cacheControlDirectiveNames(String? cacheControl) {
    if (cacheControl == null) {
      return const {};
    }
    return {
      for (final directive in cacheControl.split(','))
        directive.split('=').first.trim().toLowerCase(),
    };
  }

  /// ヘッダ名が `Set-Cookie` か `Set-Cookie2` かどうかを返します。
  ///
  /// [name] ヘッダ名。大文字小文字は区別しません。
  ///
  /// Returns: どちらかなら `true`。
  bool _isSetCookieHeaderName(String name) {
    final lowerName = name.toLowerCase();
    return lowerName == 'set-cookie' || lowerName == 'set-cookie2';
  }

  /// 上流へ送る前の持ち主と、ログインの転送の状況を控えます。
  ///
  /// 応答を保存するときに [_hasCacheOwnerChangedSince] で比べ、送った
  /// Cookie と保存する持ち主が別の利用者にならないようにします。
  ///
  /// [holdsQueueOwnerGate] この要求そのものがログインとして
  ///   [_enterQueueOwnerGateIfSignIn] で送信を止めている場合は `true`。
  ///   自分の分は、転送中のログインに数えません。
  ///
  /// Returns: 控えた持ち主と、ログインの転送の状況。
  _CacheOwnerSnapshot _captureCacheOwner({bool holdsQueueOwnerGate = false}) {
    return (
      owner: _currentQueueOwner,
      gateGeneration: _queueOwnerGateGeneration,
      ownGateCount: holdsQueueOwnerGate ? 1 : 0,
      signInInProgress: _queueOwnerGateCount > (holdsQueueOwnerGate ? 1 : 0),
    );
  }

  /// [snapshot] を控えた後に、持ち主が変わったか、ログインや
  /// [restoreCookies] が始まったか、控えた時点か今それらが転送中かを返します。
  ///
  /// [snapshot] [_captureCacheOwner] で控えた値。
  ///
  /// Returns: どれかに当てはまる場合は `true`。
  bool _hasCacheOwnerChangedSince(_CacheOwnerSnapshot snapshot) {
    return snapshot.signInInProgress ||
        snapshot.owner != _currentQueueOwner ||
        snapshot.gateGeneration != _queueOwnerGateGeneration ||
        _queueOwnerGateCount > snapshot.ownGateCount;
  }

  /// キャッシュの記録を、現在の利用者へ返してよいかどうかを返します。
  ///
  /// 持ち主のタグ（[cacheOwnerTagField]）が無い記録（0.25.0 以前の記録と、
  /// 利用者ごとでない応答）は返してよいものとします。タグがある記録は、
  /// [ProxyConfig.queueOwnerResolver] があり、現在の持ち主がタグと一致する
  /// 場合だけ返してよいものとします。正体の分からない持ち主
  /// （[_unresolvedQueueOwnerPrefix] で始まる値）も 1 人の持ち主として
  /// 比べるため、その間に保存した記録は、持ち主が変わるまで返します。
  /// 持ち主がまだ無い間は [_noOwnerCacheTag] を現在の持ち主として比べます。
  ///
  /// [data] 記録またはそのメタデータ。
  ///
  /// Returns: 返してよい場合は `true`。
  bool _isCacheOwnerMatched(Map data) {
    final ownerTag = data[cacheOwnerTagField];
    if (ownerTag == null) {
      return true;
    }
    final currentOwner = _config?.queueOwnerResolver != null
        ? (_currentQueueOwner ?? _noOwnerCacheTag)
        : null;
    return ownerTag is String &&
        currentOwner != null &&
        ownerTag == currentOwner;
  }

  /// `no-store` を無視して保存してよいかどうかを判定します。
  ///
  /// [ProxyConfig.forceCachePaths] に一致していても、利用者ごとに異なる応答や
  /// URL だけでは復元できない応答は保存しません。指定したのにオフラインで
  /// 使えない原因を追えるよう、除外した場合は
  /// [ProxyEventType.cacheSkipped] を理由付きで発行します。
  ///
  /// [path] リクエストのパス。
  /// [requestHeaders] リクエストヘッダ。
  /// [responseHeaders] 上流レスポンスのヘッダ。
  /// [eventUrl] イベントに載せる URL。
  ///
  /// Returns: `no-store` を無視して保存してよい場合は `true`。
  bool _resolveForceCacheAllowance({
    required String path,
    required Map<String, String> requestHeaders,
    required Map<String, String> responseHeaders,
    required String eventUrl,
  }) {
    // 既定では設定が空のため、ヘッダを走査する前に打ち切る
    if (_forceCachePatterns.isEmpty) {
      return false;
    }

    // no-store が無ければ通常の保存判定で足りるため、判定も通知も行わない
    final cacheControl =
        _getHeaderValueIgnoreCase(responseHeaders, 'cache-control')
            ?.toLowerCase();
    if (cacheControl == null || !cacheControl.contains('no-store')) {
      return false;
    }

    if (!_matchesForceCachePath(path)) {
      return false;
    }

    final skipReason = _findForceCacheSkipReason(
      requestHeaders: requestHeaders,
      responseHeaders: responseHeaders,
    );
    if (skipReason != null) {
      _emitEvent(ProxyEventType.cacheSkipped, eventUrl, {
        'reason': skipReason,
      });
      return false;
    }

    return true;
  }

  /// パスが [ProxyConfig.forceCachePaths] に一致するかどうかを返します。
  ///
  /// [path] 判定するリクエストのパス。
  ///
  /// Returns: 一致する場合は `true`。
  bool _matchesForceCachePath(String path) {
    if (_forceCachePatterns.isEmpty) {
      return false;
    }

    // 照合対象はパスのみのため、クエリとフラグメントを落とす
    final pathOnly = path.split('?').first.split('#').first;
    return _forceCachePatterns.any((pattern) => pattern.matches(pathOnly));
  }

  /// 保存を見送る理由を返します。
  ///
  /// [requestHeaders] リクエストヘッダ。
  /// [responseHeaders] 上流レスポンスのヘッダ。
  ///
  /// Returns: 見送る理由。保存してよい場合は `null`。
  String? _findForceCacheSkipReason({
    required Map<String, String> requestHeaders,
    required Map<String, String> responseHeaders,
  }) {
    // セッションを端末へ残し、復元時にそのまま返してしまうため保存しない
    if (_getHeaderValueIgnoreCase(responseHeaders, 'set-cookie') != null) {
      return 'set-cookie';
    }

    // キャッシュキーは URL のみで、リクエストヘッダ差を区別できない
    final vary = _getHeaderValueIgnoreCase(responseHeaders, 'vary');
    if (vary != null && !_isAcceptEncodingOnlyVary(vary)) {
      return 'vary';
    }

    // 利用者ごとに異なる応答を共有の保存領域へ書かない
    if (_getHeaderValueIgnoreCase(requestHeaders, 'authorization') != null) {
      return 'authorization';
    }

    return null;
  }

  /// `Vary` が `Accept-Encoding` だけを指しているかどうかを返します。
  ///
  /// proxy は転送、キュー再送、ウォームアップのいずれでも上流へ同じ
  /// `Accept-Encoding` を送り、gzip は解凍してから保存するため、受け取る
  /// 応答は常に 1 種類です。`Accept-Encoding` だけを理由に保存を見送っても
  /// 守れるものが無く、圧縮を有効にしたサーバでは画面の HTML や JS が
  /// まとめて保存対象から外れてしまいます。
  ///
  /// `*` や他のヘッダ名を含む場合は、URL だけでは応答を復元できないため
  /// 従来どおり保存を見送ります。
  ///
  /// [vary] 応答の `Vary` ヘッダ値。
  ///
  /// Returns: `Accept-Encoding` だけを指している場合は `true`。
  bool _isAcceptEncodingOnlyVary(String vary) {
    final tokens = vary
        .split(',')
        .map((token) => token.trim().toLowerCase())
        .where((token) => token.isNotEmpty);

    // 値が空の Vary は差の生じる要求ヘッダを示さないため、保存を妨げない
    return tokens.every((token) => token == 'accept-encoding');
  }

  /// HTTP 日時を解析します。
  ///
  /// [value] 解析する `Expires` などのヘッダ値。
  ///
  /// Returns: 解析できた日時。解釈できない場合は `null`。
  DateTime? _tryParseHttpDate(String value) {
    try {
      return HttpDate.parse(value);
    } catch (_) {
      return null;
    }
  }

  /// Cache-Control から秒数指定ディレクティブを抽出します。
  int? _extractCacheControlSeconds(String? cacheControl, String directive) {
    if (cacheControl == null || cacheControl.isEmpty) {
      return null;
    }

    final pattern = RegExp('(?:^|,)\\s*$directive=(\\d+)');
    final match = pattern.firstMatch(cacheControl.toLowerCase());
    return int.tryParse(match?.group(1) ?? '');
  }

  /// Content-Type に対応する TTL / stale 秒数を解決します。
  int _resolveContentTypeDurationSeconds(
    Map<String, int>? settings,
    String contentType,
    int fallbackSeconds,
  ) {
    if (settings == null || settings.isEmpty) {
      return fallbackSeconds;
    }

    final normalizedContentType =
        contentType.split(';').first.trim().toLowerCase();
    final direct = settings[normalizedContentType];
    if (direct != null) {
      return direct;
    }

    final slashIndex = normalizedContentType.indexOf('/');
    if (slashIndex > 0) {
      final wildcardKey = '${normalizedContentType.substring(0, slashIndex)}/*';
      final wildcard = settings[wildcardKey];
      if (wildcard != null) {
        return wildcard;
      }
    }

    return settings['default'] ?? fallbackSeconds;
  }

  /// キャッシュのStale有効期限を算出します。
  ///
  /// TTL期限切れ後でも一定期間はStaleキャッシュとして
  /// 使用可能な期限をContent-Type別に算出します。
  ///
  /// [expiresAt] Fresh 期限の日時。
  /// [contentType] コンテンツタイプ。
  ///
  /// Returns: Stale有効期限の日時。
  DateTime _calculateStaleExpiration(DateTime expiresAt, String contentType) {
    final stalePeriod = _resolveContentTypeDurationSeconds(
      _config?.cacheStale,
      contentType,
      259200,
    );
    return expiresAt.add(Duration(seconds: stalePeriod));
  }

  /// キューの再試行バックオフ秒数を計算します。
  ///
  /// [retryCount] は 1 から始まる再試行回数です。
  int _getBackoffDelay(int retryCount) {
    final List<int>? backoff = _config?.retryBackoffSeconds;
    if (backoff != null && backoff.isNotEmpty) {
      final idx = retryCount - 1;
      if (idx < backoff.length) return backoff[idx];
      return backoff.last;
    }

    // デフォルトのバックオフシーケンス（安全側）
    final defaultSeq = [1, 2, 5, 10, 20, 30];
    final idx = retryCount - 1;
    if (idx < defaultSeq.length) return defaultSeq[idx];
    return defaultSeq.last;
  }

  /// リトライスケジュールを更新したキューデータの写しを返します。
  ///
  /// Box から読んだ Map は Hive がメモリ上に持つ値そのものです。直接
  /// 書き換えると、保存する前に他の処理（再送結果を待つ処理など）から新しい
  /// 状態が見え、保存に失敗した場合も書き換えたまま残って、失敗時の処理が
  /// 再試行回数を二重に増やします。そのため [data] は変えず、写しを更新して
  /// 返します。呼び出し側は写しを `put` します。
  ///
  /// 再試行回数を 1 増やし、[ProxyConfig.retryBackoffSeconds] の待ち時間の後を
  /// 次の送信時刻にします。[retryAfter] がそれより後の場合は [retryAfter] を
  /// 使います。ただし、今から [_maxRetryAfter] より後にはしません（通常の
  /// 待ち時間の方が長い場合は、通常の待ち時間を使います）。
  ///
  /// [data] 元のキューデータ。変更しません。
  /// [retryAfter] 上流が `Retry-After` で指定した送信時刻。無い場合は `null`。
  ///
  /// Returns: `retryCount` と `nextRetryAt` を更新した写し。
  Map _withRetrySchedule(Map data, {DateTime? retryAfter}) {
    final retryCount = (data['retryCount'] as int? ?? 0) + 1;
    final backoffSeconds = _getBackoffDelay(retryCount);
    final now = DateTime.now();
    var nextRetryAt = now.add(Duration(seconds: backoffSeconds));
    if (retryAfter != null && retryAfter.isAfter(nextRetryAt)) {
      final limit = now.add(_maxRetryAfter);
      if (!retryAfter.isAfter(limit)) {
        nextRetryAt = retryAfter.toLocal();
      } else if (limit.isAfter(nextRetryAt)) {
        nextRetryAt = limit;
      }
    }
    return Map.of(data)
      ..['retryCount'] = retryCount
      ..['nextRetryAt'] = nextRetryAt.toIso8601String();
  }

  /// `Retry-After` ヘッダの値を、送信してよい時刻へ変換します。
  ///
  /// 秒数（`120`。数字だけ）と HTTP の日時（`Wed, 21 Oct 2026 07:28:00 GMT`）の
  /// どちらの形式も受け付けます。秒数は [_maxRetryAfter] で抑えてから時刻に
  /// するため、桁の大きな値でも例外になりません。
  ///
  /// [value] ヘッダの値。無い場合は `null`。
  ///
  /// Returns: 送信してよい時刻。値が無い場合と、解釈できない場合は `null`。
  DateTime? _parseRetryAfter(String? value) {
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) {
      return null;
    }

    if (RegExp(r'^\d+$').hasMatch(trimmed)) {
      // int に収まらない桁数も、上限の秒数として扱う
      final seconds = int.tryParse(trimmed);
      final maxSeconds = _maxRetryAfter.inSeconds;
      return DateTime.now().add(Duration(
        seconds: seconds == null || seconds > maxSeconds ? maxSeconds : seconds,
      ));
    }

    try {
      return HttpDate.parse(trimmed).toLocal();
    } catch (_) {
      // 形式の誤り（HttpException）に限らず、解釈できない値は無視する
      return null;
    }
  }

  /// 保存領域内で重複しない一意なキーを生成します。
  ///
  /// マイクロ秒精度のタイムスタンプへ同一マイクロ秒内の連番を付与します。
  /// ミリ秒精度のキーでは同一ミリ秒に保存したデータが上書きで失われるため、
  /// 精度と連番の両方で衝突を防ぎます。
  ///
  /// Hive はキーの辞書順で列挙するため、タイムスタンプと連番はゼロ埋めして
  /// 辞書順と時系列順を一致させます。既存キーと衝突した場合は連番を進めて
  /// 再生成するため、処理は必ず終了します。
  ///
  /// [box] 重複を確認する保存領域。`null` の場合は確認を省略します。
  /// [otherBox] あわせて重複を確認する保存領域。移行を待っている旧平文 Box を
  ///   指定し、書き写しで同じキーが重ならないようにします。
  ///
  /// Returns: 生成された一意なキー。
  String _generateUniqueStorageKey(Box? box, [Box? otherBox]) {
    while (true) {
      final microseconds = DateTime.now().microsecondsSinceEpoch;
      if (microseconds == _lastStorageKeyMicroseconds) {
        _storageKeySequence++;
      } else {
        _lastStorageKeyMicroseconds = microseconds;
        _storageKeySequence = 0;
      }

      final timestampPart =
          microseconds.toString().padLeft(_storageKeyTimestampDigits, '0');
      final sequencePart = _storageKeySequence
          .toString()
          .padLeft(_storageKeySequenceDigits, '0');
      final key = '$timestampPart-$sequencePart';

      final usedInBox = box != null && box.containsKey(key);
      final usedInOtherBox =
          otherBox != null && otherBox.isOpen && otherBox.containsKey(key);
      if (!usedInBox && !usedInOtherBox) {
        return key;
      }
    }
  }

  /// HTTPリクエストをキューに保存します。
  ///
  /// オフライン時や上流サーバエラー時に非-GETリクエストを
  /// キューに保存し、オンライン復帰時に自動再送します。
  ///
  /// 要求の内容（メソッド、URL、本文）の SHA-256 も保存し、画面が同じ
  /// べき等性キーで送り直した場合に、同じ要求かどうかを見分けます。
  ///
  /// 保存領域が使えない場合と、キューの投入のロックを上限時間内に取得
  /// できなかった場合は、保存せずに [ProxyEventType.errorOccurred]
  /// （`phase: queueSave`、`reason: storageUnavailable` か `lockTimeout`）
  /// を発行します。
  ///
  /// [request] キューに保存するHTTPリクエスト。
  /// [owner] 要求を受け付けた時点の持ち主（[_currentQueueOwner]）。
  ///   [ProxyConfig.queueOwnerResolver] がある場合だけ記録します。キューへ
  ///   入れる時点で読み直さないのは、上流が応答を待たせている間に別の
  ///   利用者がログインしても、その利用者の要求にしないためです。
  /// [bodyBytes] 既に読み取り済みのリクエストボディ。
  /// [idempotency] 転送時に決定済みのべき等性キーと、その出所。
  ///   省略した場合はこの時点で決定します。
  /// [acceptedAt] 転送時に決定済みの受付時刻。省略した場合はこの時点で決定します。
  ///
  /// Returns: 保存の結果。`queueId` は保存に使用したキュー ID で、保存領域が
  ///   使えない場合、キューの投入のロックを上限時間内に取得できなかった場合、
  ///   キューの上限を超える場合、または同じべき等性キーの別の要求がある
  ///   場合は `null`。`queueFull` はキューの上限を超えたため保存しなかった
  ///   場合に `true`。`idempotencyConflict` は、画面が指定したべき等性キーの
  ///   要求が、持ち主か内容の違う要求としてキューにあるため保存しなかった
  ///   場合に `true`。同じ持ち主の同じ内容なら、上限を超えていても既存の
  ///   キュー ID を返します。
  Future<_QueueSaveResult> _queueRequest(
    shelf.Request request, {
    required String? owner,
    List<int>? bodyBytes,
    ({String value, bool suppliedByClient})? idempotency,
    String? acceptedAt,
  }) async {
    final List<int> body;
    if (request.method == 'GET') {
      body = <int>[];
    } else {
      body = bodyBytes ?? await _readRequestBodyBytes(request);
    }

    // NOTE: キュー再送は HttpClient で行うため、必ず絶対URLを保存する。
    // 旧バージョン互換のため、相対URLを保存していたデータは _sendQueuedRequest 側で補正する。
    final upstreamUrl = _buildUpstreamUrl(request);

    final queueData = {
      'url': upstreamUrl,
      'method': request.method,
      // 保存した Cookie も再送で送るため、上流へ渡さないものは残さない
      'headers': _filterQueuedRequestHeaders(request),
      'body': body,
      'queuedAt': DateTime.now().toIso8601String(),
      // 隔離からの再送でも変わらない、最初に受け付けた時点
      'acceptedAt': acceptedAt ?? _resolveAcceptedAt(),
      'retryCount': 0,
      'nextRetryAt': DateTime.now().toIso8601String(),
      // 画面が同じべき等性キーで別の内容を送った場合を見分ける
      _requestFingerprintField: _requestFingerprint(
        method: request.method,
        url: upstreamUrl,
        body: body,
      ),
    };

    // 別の利用者がログインした後に、そのセッションで送らないよう持ち主を残す
    final queueOwner = _config?.queueOwnerResolver != null ? owner : null;
    if (queueOwner != null) {
      queueData[_queueOwnerField] = queueOwner;
    }

    final resolved = (_config?.enableIdempotencyKey ?? true)
        ? (idempotency ?? _resolveIdempotencyKey(request))
        : null;
    if (resolved != null) {
      queueData['idempotencyKey'] = resolved.value;
    }

    // 上限の判定から保存までの間に、別の要求が空きを使わないよう 1 件ずつ行う。
    // ロックを取れない場合は、保存領域を使えない場合と同じく保存しない
    try {
      return await _queueEnqueueLock.synchronized(() async {
        // 停止で閉じた後に、転送中だった要求が失敗して届いても書き込まない
        final box = _queueBox;
        if (box == null || !box.isOpen) {
          _emitQueueSaveFailure(request, reason: 'storageUnavailable');
          return _queueNotSaved;
        }

        // クライアントが同じキーで送り直した場合、キューへ二重に積まない。
        // 生成したキーは一致し得ないため、指定された場合だけ探索する。
        if (resolved != null && resolved.suppliedByClient) {
          final existing = _findQueuedByIdempotencyKey(box, resolved.value);
          if (existing != null) {
            // 別の持ち主か別の内容の要求に、そのキュー ID を渡さない
            if (!_isSameQueuedRequest(existing.data, queueData)) {
              return (
                queueId: null,
                queueFull: false,
                idempotencyConflict: true,
              );
            }
            return (
              queueId: existing.key,
              queueFull: false,
              idempotencyConflict: false,
            );
          }
        }

        // 上限を超える場合は保存せず、503 と `"error":"queue_full"` を返させる。
        // 既にキューにある要求は消さない
        final entryBytes = _estimateQueuedEntryBytes(queueData);
        final exceededLimit = _findExceededQueueLimit(box, entryBytes);
        if (exceededLimit != null) {
          _emitEvent(ProxyEventType.errorOccurred, request.url.toString(), {
            'phase': 'queueLimit',
            'limit': exceededLimit,
          });
          return (queueId: null, queueFull: true, idempotencyConflict: false);
        }

        await _storageTestHooks?.beforeQueueEntrySaved?.call();
        if (!box.isOpen) {
          _emitQueueSaveFailure(request, reason: 'storageUnavailable');
          return _queueNotSaved;
        }
        final key = _generateUniqueStorageKey(box, _legacyQueueBox);
        await box.put(key, queueData);
        _queueEntryBytes[key] = entryBytes;
        return (queueId: key, queueFull: false, idempotencyConflict: false);
      }, timeout: _storageLockTimeout);
    } on TimeoutException {
      _emitQueueSaveFailure(request, reason: 'lockTimeout');
      return _queueNotSaved;
    }
  }

  /// キューへ保存しなかったことを [ProxyEventType.errorOccurred] で知らせます。
  ///
  /// `data` には `phase: queueSave` と [reason] だけを載せ、要求のヘッダと
  /// 本文は載せません。
  ///
  /// [request] 保存しなかった要求。
  /// [reason] 保存しなかった理由（`storageUnavailable` か `lockTimeout`）。
  void _emitQueueSaveFailure(shelf.Request request, {required String reason}) {
    _emitEvent(ProxyEventType.errorOccurred, request.url.toString(), {
      'phase': 'queueSave',
      'reason': reason,
    });
  }

  /// 要求の内容から、同じ要求かどうかを見分ける値を作ります。
  ///
  /// メソッド、URL、本文を区切りが曖昧にならない形で並べ、SHA-256 を取り
  /// ます。メソッドと URL は改行を含まないため、改行で区切ります。
  ///
  /// [method] 要求のメソッド。
  /// [url] 保存する上流の URL。
  /// [body] 要求本文。
  ///
  /// Returns: SHA-256 を 16 進数で表した文字列。
  String _requestFingerprint({
    required String method,
    required String url,
    required List<int> body,
  }) {
    final bytes = BytesBuilder(copy: false)
      ..add(utf8.encode('${method.toUpperCase()}\n$url\n'))
      ..add(body);
    return sha256.convert(bytes.takeBytes()).toString();
  }

  /// キューにある要求と、これから保存する要求が同じかどうかを返します。
  ///
  /// 持ち主と内容の指紋（[_requestFingerprintField]）を比べます。指紋の無い
  /// 0.25.0 以前の要求は、メソッドと URL で比べます。
  ///
  /// [existing] キューにある要求のデータ。
  /// [incoming] これから保存する要求のデータ。
  ///
  /// Returns: 同じ要求とみなせる場合は `true`。
  bool _isSameQueuedRequest(Map existing, Map incoming) {
    // 判定関数が無い間は持ち主を使わないため、前に記録した持ち主も比べない
    if (_config?.queueOwnerResolver != null &&
        existing[_queueOwnerField] != incoming[_queueOwnerField]) {
      return false;
    }
    final existingFingerprint = existing[_requestFingerprintField];
    if (existingFingerprint is String) {
      return existingFingerprint == incoming[_requestFingerprintField];
    }
    return existing['method'] == incoming['method'] &&
        existing['url'] == incoming['url'];
  }

  /// キューへ 1 件加えると超える上限を返します。
  ///
  /// [box] 暗号化キューの Box。
  /// [entryBytes] 加える要求の大きさ（[_estimateQueuedEntryBytes]）。
  ///
  /// Returns: 件数の上限を超える場合は `count`、合計サイズの上限を超える場合
  ///   （1 件で上限を超える場合を含む）は `bytes`、超えない場合は `null`。
  String? _findExceededQueueLimit(Box box, int entryBytes) {
    final usage = _measureQueueUsage(box);
    final maxCount = _config?.queueMaxCount ?? _defaultQueueMaxCount;
    final maxBytes = _config?.queueMaxBytes ?? _defaultQueueMaxBytes;
    if (usage.count + 1 > maxCount) {
      return 'count';
    }
    if (usage.bytes + entryBytes > maxBytes) {
      return 'bytes';
    }
    return null;
  }

  /// キューにある要求の件数と合計サイズを返します。
  ///
  /// 暗号化キューと、移行を待っている旧平文キューのキーを合わせて数えます
  /// （移行はキーを保ったまま書き写すため、同じキーは 1 件として数えます）。
  /// 大きさは [_queueEntryBytes] の控えを使い、控えに無いキーだけ Box の値
  /// から数えます。Box に無くなったキーは控えから外します。Box が開き直されて
  /// いた場合は控えを捨てて数え直します。
  ///
  /// [box] 暗号化キューの Box。
  ///
  /// Returns: 件数と合計サイズ（バイト）。
  ({int count, int bytes}) _measureQueueUsage(Box box) {
    final legacyBox = _legacyQueueBox;
    final openLegacyBox =
        legacyBox != null && legacyBox.isOpen ? legacyBox : null;
    if (!identical(_queueEntryBytesBox, box) ||
        !identical(_queueEntryBytesLegacyBox, openLegacyBox)) {
      _queueEntryBytes.clear();
      _queueEntryBytesBox = box;
      _queueEntryBytesLegacyBox = openLegacyBox;
    }

    final keys = <String>{};
    for (final source in [box, openLegacyBox]) {
      if (source == null || !source.isOpen) {
        continue;
      }
      for (final rawKey in source.keys) {
        final key = rawKey.toString();
        if (!keys.add(key) || _queueEntryBytes.containsKey(key)) {
          continue;
        }
        final data = source.get(rawKey);
        _queueEntryBytes[key] =
            data is Map ? _estimateQueuedEntryBytes(data) : 0;
      }
    }
    _queueEntryBytes.removeWhere((key, _) => !keys.contains(key));

    var bytes = 0;
    for (final size in _queueEntryBytes.values) {
      bytes += size;
    }
    return (count: keys.length, bytes: bytes);
  }

  /// キューの大きさの控えを捨てます。
  ///
  /// Box を閉じた後に、閉じた Box の控えを持ち続けないようにするために呼びます。
  void _clearQueueEntryBytes() {
    _queueEntryBytes.clear();
    _queueEntryBytesBox = null;
    _queueEntryBytesLegacyBox = null;
  }

  /// キューの要求の大きさを、URL とヘッダの名前・値の UTF-8 長と本文の長さ
  /// から求めます。
  ///
  /// 再送の予定時刻などの管理用の項目は数えません。
  ///
  /// [data] キューの要求の記録。
  ///
  /// Returns: 大きさ（バイト）。
  int _estimateQueuedEntryBytes(Map data) {
    var size = 0;
    final url = data['url'];
    if (url is String) {
      size += utf8.encode(url).length;
    }

    final headers = data['headers'];
    if (headers is Map) {
      for (final header in headers.entries) {
        size += utf8.encode(header.key.toString()).length +
            utf8.encode(header.value.toString()).length;
      }
    }

    final body = data['body'];
    if (body is List) {
      size += body.length;
    }
    return size;
  }

  /// リクエストに適用するべき等性キーを決定します。
  ///
  /// クライアントが付与済みの場合はその値を尊重し、無い場合は生成します。
  ///
  /// [request] 対象のHTTPリクエスト。
  ///
  /// Returns: べき等性キーと、クライアントが指定した値かどうか。
  ({String value, bool suppliedByClient}) _resolveIdempotencyKey(
    shelf.Request request,
  ) {
    final headerName =
        _config?.idempotencyHeaderName ?? _defaultIdempotencyHeaderName;
    final supplied = request.headers[headerName]?.trim();
    if (supplied != null && supplied.isNotEmpty) {
      return (value: supplied, suppliedByClient: true);
    }

    // 同じ内容の会計が連続しても別の要求として扱えるよう、内容ではなく乱数で採番する
    final buffer = StringBuffer();
    for (var i = 0; i < 4; i++) {
      buffer.write(
        _idempotencyKeyRandom
            .nextInt(0x100000000)
            .toRadixString(16)
            .padLeft(8, '0'),
      );
    }
    return (value: buffer.toString(), suppliedByClient: false);
  }

  /// 同じべき等性キーを持つキュー項目を探します。
  ///
  /// 移行を待っている旧平文キューも探します。
  ///
  /// [box] 対象のキュー保存領域。
  /// [idempotencyKey] 検索するべき等性キー。
  ///
  /// Returns: 見つかったキュー ID とそのデータ。無い場合は `null`。
  ({String key, Map data})? _findQueuedByIdempotencyKey(
    Box box,
    String idempotencyKey,
  ) {
    for (final candidate in [box, _legacyQueueBox]) {
      if (candidate == null || !candidate.isOpen) {
        continue;
      }

      for (final key in candidate.keys) {
        final data = candidate.get(key) as Map?;
        if (data != null && data['idempotencyKey'] == idempotencyKey) {
          return (key: key.toString(), data: data);
        }
      }
    }

    return null;
  }

  /// べき等性キーの Box に記録するときのキーを作ります。
  ///
  /// 画面が送るべき等性キーをそのまま平文の Box へ残さないよう、保存領域の
  /// 暗号化鍵から用途ごとに分けて導出した鍵（[_idempotencyKeyHmacLabel]）で
  /// HMAC-SHA256 を作り、16 進数で表した値に [_idempotencyHiveKeyPrefix] を
  /// 付けます（67 バイト）。持ち主の HMAC（[_queueOwnerDigest]）と同じ
  /// 導出の仕組みです。
  ///
  /// [idempotencyKey] べき等性キー。
  ///
  /// Returns: Box のキー。保存領域の暗号化鍵が無い場合は `null`。
  String? _idempotencyStorageKey(String idempotencyKey) {
    final key = _storageEncryptionKey;
    if (key == null) {
      return null;
    }
    final hmacKey =
        Hmac(sha256, key).convert(utf8.encode(_idempotencyKeyHmacLabel)).bytes;
    final digest = Hmac(sha256, hmacKey).convert(utf8.encode(idempotencyKey));
    return '$_idempotencyHiveKeyPrefix$digest';
  }

  /// 上流へ届いたことが確認済みのべき等性キーかどうかを返します。
  ///
  /// 新しい形式（[_idempotencyStorageKey]）と、0.25.0 以前の形式
  /// （[legacyToHiveKey]）の両方で照会します。0.25.0 以前の記録は、保持期間を
  /// 過ぎると [_purgeExpiredIdempotencyKeys] が削除します。
  ///
  /// [idempotencyKey] 判定するべき等性キー。
  ///
  /// Returns: 送信済みとして扱う場合は `true`。
  bool _isIdempotencyKeyCompleted(String idempotencyKey) {
    final box = _idempotencyBox;
    if (box == null || !box.isOpen) {
      return false;
    }

    final retention =
        _config?.idempotencyRetention ?? _defaultIdempotencyRetention;
    final storageKey = _idempotencyStorageKey(idempotencyKey);
    for (final candidate in [
      if (storageKey != null) storageKey,
      legacyToHiveKey(idempotencyKey),
    ]) {
      final completedAt = box.get(candidate);
      if (completedAt is! String) {
        continue;
      }
      final parsed = DateTime.tryParse(completedAt);
      if (parsed != null && DateTime.now().difference(parsed) < retention) {
        return true;
      }
    }
    return false;
  }

  /// 上流へ届いたべき等性キーを記録します。
  ///
  /// 新しい形式（[_idempotencyStorageKey]）のキーで記録し、画面が送った
  /// キーは Box に残しません。保存領域の暗号化鍵が無い場合は記録しません。
  ///
  /// [idempotencyKey] 記録するべき等性キー。
  Future<void> _recordIdempotencyKey(String idempotencyKey) async {
    final box = _idempotencyBox;
    final storageKey = _idempotencyStorageKey(idempotencyKey);
    if (box == null || !box.isOpen || storageKey == null) {
      return;
    }

    await box.put(storageKey, DateTime.now().toIso8601String());
  }

  /// 保持期間を過ぎたべき等性キーを削除します。
  ///
  /// 0.25.0 以前の形式の記録も同じく削除します。削除した場合は、消した
  /// 記録をファイルに残す期間を短くするため Box を圧縮します（フラッシュ上の
  /// 物理的な消去は保証しません）。
  ///
  /// エラーが発生しても例外をスローしません。
  Future<void> _purgeExpiredIdempotencyKeys() async {
    final box = _idempotencyBox;
    if (box == null || !box.isOpen) {
      return;
    }

    try {
      final retention =
          _config?.idempotencyRetention ?? _defaultIdempotencyRetention;
      final threshold = DateTime.now().subtract(retention);

      var deleted = false;
      for (final key in box.keys.toList()) {
        final recordedAt = DateTime.tryParse(box.get(key) as String? ?? '');
        if (recordedAt == null || recordedAt.isBefore(threshold)) {
          await box.delete(key);
          deleted = true;
        }
      }
      if (deleted) {
        await box.compact();
      }
    } catch (e) {
      // 期限切れの削除に失敗しても運用は継続する
    }
  }

  /// 上流サーバからリソースを取得します。
  ///
  /// キャッシュの事前ウォームアップやテスト用に
  /// 特定のパスのGETリクエストを送信します。
  ///
  /// [path] 取得するリソースの相対パス。
  /// [timeout] タイムアウト秒数（デフォルト:30秒）。
  ///
  /// Returns: HTTPレスポンスと、上流へ `Cookie` ヘッダを送ったかどうか
  ///   （応答を利用者ごとのものとして扱うかの判定に使います）。
  Future<({http.Response response, bool sentCookies})> _fetchFromUpstream(
    String path, {
    int? timeout,
  }) async {
    if (_config?.origin.isEmpty ?? true) {
      throw Exception('上流サーバのオリジンが設定されていません');
    }

    final uri = _buildUpstreamUriFromParts(path: path);
    final client = _getOrCreateHttpClient();

    // 転送と同じく、待ち時間が段階ごとに積み上がらないよう締め切りで管理する
    final deadline = DateTime.now().add(
      timeout != null
          ? Duration(seconds: timeout)
          : (_config?.requestTimeout ?? _defaultRequestTimeout),
    );

    try {
      final request =
          await client.getUrl(uri).timeout(_remainingUntil(deadline));
      // 転送経路と同じ値を送り、保存する応答が経路によって割れないようにする
      request.headers.set('accept-encoding', _upstreamAcceptEncoding);

      // 転送経路と同じく Cookie Jar を送る。認証が必要な資源を
      // ウォームアップで取得できるようにするために必要。
      final cookieHeader = await _buildCookieHeaderForUri(uri);
      final sentCookies = cookieHeader != null && cookieHeader.isNotEmpty;
      if (sentCookies) {
        request.headers.set('cookie', cookieHeader);
      }

      final response = await request.close().timeout(_remainingUntil(deadline));

      final bodyBytes = await (() async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in response) {
          builder.add(chunk);
        }
        return builder.takeBytes();
      })()
          .timeout(_remainingUntil(deadline));

      final headerSnapshot =
          ResponseHeaderSnapshot.fromHttpHeaders(response.headers);
      await _storeResponseCookies(
        requestUri: uri,
        setCookieHeaders: headerSnapshot.setCookieHeaders,
        fromMirroredOrigin: !_isSameOriginAsConfiguredOrigin(uri),
      );

      final decoded = _decodeUpstreamBody(
        method: 'GET',
        statusCode: response.statusCode,
        headers: _sanitizeResponseHeaders(headerSnapshot.flattenedHeaders),
        body: bodyBytes,
      );

      return (
        response: http.Response.bytes(
          decoded.body,
          response.statusCode,
          headers: decoded.headers,
        ),
        sentCookies: sentCookies,
      );
    } finally {
      // 共有クライアントをここで閉じない
    }
  }

  /// バックグラウンドタスクを開始します。
  ///
  /// キューの消化、期限切れキャッシュのパージなどを
  /// 定期実行するタイマーを設定します。
  void _startBackgroundTasks() {
    // 既存タイマーがあれば止めてから再設定（再起動時の多重実行防止）
    _queueDrainTimer?.cancel();
    _cachePurgeTimer?.cancel();

    // キュー消化タイマーを開始（重複実行は _drainQueue 内でガード）
    _queueDrainTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      // ignore: discarded_futures
      _runPeriodicQueueTasks();
    });

    // キャッシュパージタイマーを開始
    _cachePurgeTimer = Timer.periodic(const Duration(hours: 1), (timer) {
      // ignore: discarded_futures
      _purgeExpiredCache();
      // ignore: discarded_futures
      _purgeExpiredIdempotencyKeys();
      // ignore: discarded_futures
      _enforceRetentionLimits();
    });

    // 鍵を生成したインスタンスでは、待ち時間の後に旧平文 Box を移行する
    _scheduleDeferredMigration();

    // 定期ヘルスチェックを設定（既定では無効）
    _startHealthCheckTimer();
  }

  /// 5 秒ごとの定期処理として、遅らせた移行とキュー消化を順に実行します。
  ///
  /// 移行はキュー消化と同じ排他を使うため、移行が終わるのを待ってから
  /// キュー消化を始めます。移行が失敗し続けても、キュー消化がこの回を
  /// 見送り続けないようにするためです。
  Future<void> _runPeriodicQueueTasks() async {
    await _runDeferredMigration();
    await _drainQueue();
  }

  /// キューに保存されたリクエストを消化します。
  ///
  /// オンライン時にキュー内のリクエストを順次上流サーバに送信し、
  /// 成功時はキューから削除、失敗時はバックオフで再試行します。
  Future<void> _drainQueue() async {
    // 停止直後にタイマーが発火した場合でも閉じたボックスへ触らない。
    // 遅らせた移行が排他を持っている間は、この回を見送る。
    final queueBox = _queueBox;
    if (!_isRunning ||
        _isStopping ||
        !_isUpstreamReachable ||
        queueBox == null ||
        !queueBox.isOpen ||
        _queuePauseReason != null ||
        _isQueueHeld() ||
        _queueOwnerGateCount > 0 ||
        _isDrainingQueue ||
        _queueDrainLock.isLocked) {
      return;
    }

    if (queueBox.isEmpty) {
      return;
    }

    _isDrainingQueue = true;
    // ログインで打ち切った場合は、終わった後に送り直す
    var interruptedBySignIn = false;
    try {
      await _queueDrainLock.synchronized(() async {
        final keys = _sortQueueKeysByQueuedAt(queueBox);
        // ログインが始まった後は、持ち主を決め直してから先頭から送り直す。
        // 送らずに中断した要求を飛ばして後続を送らないようにするため
        final queueOwnerGateGeneration = _queueOwnerGateGeneration;
        for (var i = 0; i < keys.length; i++) {
          // 停止した場合や上流断を検知した場合は、残りを待たせずに打ち切る。
          // 認証待ちで一時停止した場合は、順序を保つため後続を送らない。
          // 429 で送信を控えている間は、同じ上流へ後続を送らない。
          // ログインの転送中は、持ち主が決まるまで送らない
          if (!_isRunning ||
              _isStopping ||
              !queueBox.isOpen ||
              !_isUpstreamReachable ||
              _queuePauseReason != null ||
              _isQueueHeld()) {
            break;
          }
          if (_queueOwnerGateCount > 0 ||
              _queueOwnerGateGeneration != queueOwnerGateGeneration) {
            interruptedBySignIn = true;
            break;
          }

          await _processQueuedItem(queueBox, keys[i]);
          if (i % 10 == 0) {
            await Future.delayed(Duration.zero); // UIフリーズ防止
          }
        }
        // 最後の要求の送信中にログインが始まった場合も送り直す
        if (_queueOwnerGateGeneration != queueOwnerGateGeneration) {
          interruptedBySignIn = true;
        }
      });
    } finally {
      _isDrainingQueue = false;
    }

    // 転送中のログインが残っていれば、その終わりに送り直す
    if (interruptedBySignIn && _queueOwnerGateCount == 0) {
      // ignore: discarded_futures
      _drainQueue();
    }
  }

  /// キューの送信を止めている理由と、自動で再開する時刻を返します。
  ///
  /// 認証待ちの一時停止は利用者の操作が必要なため、429 の控えより優先して
  /// 返します。
  ///
  /// Returns: 止めている理由（止めていなければ `null`）と、429 の控えの場合に
  ///   再開する時刻（UTC）。
  ({QueuePauseReason? reason, DateTime? until}) _currentQueuePause() {
    final pauseReason = _queuePauseReason;
    if (pauseReason != null) {
      return (reason: pauseReason, until: null);
    }
    final holdUntil = _queueHoldUntil;
    if (_isQueueHeld() && holdUntil != null) {
      return (reason: QueuePauseReason.rateLimited, until: holdUntil.toUtc());
    }
    return (reason: null, until: null);
  }

  /// 429 を受けて、キュー全体の送信を控えているかどうかを返します。
  ///
  /// 期限を過ぎていれば控えを解除します。
  ///
  /// Returns: 控えている場合は `true`。
  bool _isQueueHeld() {
    final holdUntil = _queueHoldUntil;
    if (holdUntil == null) {
      return false;
    }
    if (DateTime.now().isBefore(holdUntil)) {
      return true;
    }
    _queueHoldUntil = null;
    return false;
  }

  /// キューのキーを保存日時の昇順に並べ替えて返します。
  ///
  /// Hive はキーの辞書順で列挙するため、旧バージョンで保存したキー形式が
  /// 残っている場合は辞書順と時系列順が一致しません。仕様【5】の FIFO 保証を
  /// キー形式に依存せず維持するため、保存日時を基準に並べ替えます。
  /// 保存日時が同一の場合は、キーを時刻として読み直した値で解決します。
  /// 移行を待っている旧平文キューと同じキーは含めません。
  ///
  /// [box] 対象のキュー保存領域。
  ///
  /// Returns: 保存日時の昇順に並べ替えたキーの一覧。
  List<dynamic> _sortQueueKeysByQueuedAt(Box box) {
    return _sortedEncryptedEntries(ProxyStorageBox.queue, box, 'queuedAt')
        .map((entry) => entry.key)
        .toList();
  }

  /// キューの個別アイテムを処理します。
  ///
  /// [box] 対象のキュー保存領域。停止処理と競合しないよう呼び出し側から受け取ります。
  /// [key] 処理するキューのキー。
  Future<void> _processQueuedItem(Box box, dynamic key) async {
    final data = box.get(key) as Map?;
    if (data == null) return;

    // 別の利用者がログインした後は、その利用者のセッションで送らない。
    // 再試行を待っている要求も、すぐに保留へ移して利用者へ知らせられるようにする
    if (_isQueueOwnerChanged(data)) {
      await _removeQueuedItemForOwnerChange(box, key as Object, data);
      return;
    }

    final itemUrl = data['url'] as String? ?? '';
    final nextRetryAtValue = data['nextRetryAt'] as String?;
    if (nextRetryAtValue != null) {
      final nextRetryAt = DateTime.tryParse(nextRetryAtValue);
      if (nextRetryAt != null && DateTime.now().isBefore(nextRetryAt)) {
        return;
      }
    }

    // 送信中にログインが成功したかを、応答を受け取った後に判定するため控える
    final authResumeGeneration = _authResumeGeneration;
    try {
      final result = await _sendQueuedRequest(
        data,
        queueOwnerGateGeneration: _queueOwnerGateGeneration,
      );

      // 本文を送る前にログインが始まったため、送らずに次の周回へ回した
      if (result.deferred) {
        return;
      }

      // 送信の後の保存が終わるまで stop() が Box を閉じないよう、保存中であることを示す
      final saving = Completer<void>();
      _queuedItemSaving = saving.future;
      try {
        // 送信中に stop() が実行された場合は閉じた保存領域へ書き込まない。
        // Box を閉じ始めた後は保存を始めず、キューに残して次の起動で再送する
        if (!box.isOpen || _isClosingStorage) {
          return;
        }

        if (result.success) {
          await box.delete(key);
          _recordResendResult(
            data,
            statusCode: result.statusCode,
            success: true,
            willRetry: false,
          );
          _emitEvent(ProxyEventType.queueDrained, itemUrl, {
            'statusCode': result.statusCode,
            'idempotencyKey': data['idempotencyKey'],
          });
        } else if (_isAuthRequiredStatusCode(result.statusCode)) {
          // ログインし直せば結果が変わるため、取り除かずに残してキューを止める
          _recordResendResult(
            data,
            statusCode: result.statusCode,
            success: false,
            willRetry: true,
          );
          _pauseQueueForAuthentication(
            key as Object,
            data,
            statusCode: result.statusCode,
            authResumeGeneration: authResumeGeneration,
          );
        } else if (result.shouldDrop) {
          await _handleRejectedQueuedItem(
            box,
            key as Object,
            data,
            statusCode: result.statusCode,
            reason: result.dropReason ?? 'dropped',
            errorMessage: result.errorMessage ?? 'HTTP ${result.statusCode}',
            responseBodyPreview: result.responseBodyPreview,
          );
        } else {
          final rescheduled =
              _withRetrySchedule(data, retryAfter: result.retryAfter);
          await _storageTestHooks?.beforeRetryScheduleSaved?.call();
          await box.put(key, rescheduled);
          if (result.statusCode == HttpStatus.tooManyRequests) {
            // 同じ上流へ後続を送り続けるとレート制限が長引くため、この要求を
            // 送り直す時刻までキュー全体の送信を控える
            _queueHoldUntil =
                DateTime.tryParse(rescheduled['nextRetryAt'] as String? ?? '');
          }
          _recordResendResult(
            data,
            statusCode: result.statusCode,
            success: false,
            willRetry: true,
          );
        }
      } finally {
        saving.complete();
        if (identical(_queuedItemSaving, saving.future)) {
          _queuedItemSaving = null;
        }
      }
    } catch (e) {
      if (!box.isOpen || _isClosingStorage) {
        return;
      }

      // 元のデータから数え直すため、保存に失敗した後でも二重に増やさない
      await box.put(key, _withRetrySchedule(data));
      // 上流へ到達できなかった場合もステータス 0 として結果を残す
      _recordResendResult(
        data,
        statusCode: 0,
        success: false,
        willRetry: true,
      );
    }
  }

  /// 上流が拒否した要求をキューから取り除き、結果を記録してイベントを
  /// 発行します。
  ///
  /// 取り除けなかった場合は、同じ要求を 5 秒ごとに送り続けないよう、次の
  /// 送信を待たせてキューに残します。
  ///
  /// [box] キューの保存領域。
  /// [key] 要求のキュー上のキー。
  /// [data] 要求のキューデータ。
  /// [statusCode] 上流が返したステータスコード。送らなかった場合は `0`。
  /// [reason] 取り除く理由。
  /// [errorMessage] 記録するエラーメッセージ。
  /// [responseBodyPreview] 隔離に残す応答本文の先頭。残さない場合は `null`。
  ///
  /// Throws:
  ///   * [TimeoutException] 隔離または履歴のロックを上限時間内に取得できなかった場合。
  Future<void> _handleRejectedQueuedItem(
    Box box,
    Object key,
    Map data, {
    required int statusCode,
    required String reason,
    required String errorMessage,
    String? responseBodyPreview,
  }) async {
    final removal = await _removeRejectedQueuedItem(
      box,
      key,
      data,
      statusCode: statusCode,
      reason: reason,
      errorMessage: errorMessage,
      responseBodyPreview: responseBodyPreview,
    );
    if (!removal.removed) {
      // 記録できない間も 5 秒ごとに同じ要求を扱い続けないよう待たせる
      await box.put(key, _withRetrySchedule(data));
    }
    _recordResendResult(
      data,
      statusCode: statusCode,
      success: false,
      dropReason: reason,
      willRetry: !removal.removed,
    );
    final event = removal.event;
    if (event != null) {
      _emitEvent(event.type, data['url'] as String? ?? '', event.data);
    }
  }

  /// 持ち主が現在の持ち主と違う要求を、送らずにキューから取り除きます。
  ///
  /// 上流が拒否した要求と同じく [ProxyConfig.dropPolicy] に従い、理由は
  /// `owner_changed`、ステータスコードは `0` です。
  ///
  /// [box] キューの保存領域。
  /// [key] 要求のキュー上のキー。
  /// [data] 要求のキューデータ。
  Future<void> _removeQueuedItemForOwnerChange(
    Box box,
    Object key,
    Map data,
  ) async {
    // 保存が終わるまで stop() が Box を閉じないよう、保存中であることを示す
    final saving = Completer<void>();
    _queuedItemSaving = saving.future;
    try {
      if (!box.isOpen || _isClosingStorage) {
        return;
      }
      await _handleRejectedQueuedItem(
        box,
        key,
        data,
        statusCode: 0,
        reason: _ownerChangedDropReason,
        errorMessage: 'Queue owner changed',
      );
    } catch (_) {
      // 記録できなかった場合は、送らずにキューへ残し、次の周回で改めて扱う
      if (box.isOpen && !_isClosingStorage) {
        await box.put(key, _withRetrySchedule(data));
      }
    } finally {
      saving.complete();
      if (identical(_queuedItemSaving, saving.future)) {
        _queuedItemSaving = null;
      }
    }
  }

  /// 上流が拒否した要求を、[ProxyConfig.dropPolicy] に従ってキューから
  /// 取り除きます。
  ///
  /// 隔離またはドロップ履歴へ記録してから取り除き、キューから消えたのに
  /// 記録が無い状態を作りません。記録できなかった場合はキューに残し、
  /// 扱いは呼び出し側が決めます。イベントは再送結果を記録した後に
  /// 発行できるよう、呼び出し側へ返します。
  ///
  /// [box] キューの保存領域。
  /// [key] 要求のキュー上のキー。
  /// [data] 要求のキューデータ。
  /// [statusCode] 上流が返したステータスコード。
  /// [reason] 取り除く理由。
  /// [errorMessage] 記録するエラーメッセージ。
  /// [responseBodyPreview] 隔離に残す応答本文の先頭。ドロップ履歴には
  ///   残しません。
  ///
  /// Returns: 取り除いたかどうかと、取り除いた場合に発行するイベント。
  ///
  /// Throws:
  ///   * [TimeoutException] 隔離または履歴のロックを上限時間内に取得できなかった場合。
  Future<
      ({
        bool removed,
        ({ProxyEventType type, Map<String, dynamic> data})? event,
      })> _removeRejectedQueuedItem(
    Box box,
    Object key,
    Map data, {
    required int statusCode,
    required String reason,
    required String errorMessage,
    String? responseBodyPreview,
  }) async {
    if ((_config?.dropPolicy ?? DropPolicy.quarantine) ==
        DropPolicy.quarantine) {
      // 本文ごと隔離してから取り除き、退避に失敗した場合は消さない
      final quarantine = await _quarantineRequest(
        data,
        statusCode: statusCode,
        reason: reason,
        errorMessage: errorMessage,
        responseBodyPreview: responseBodyPreview,
        queueBox: box,
        queueKey: key,
      );
      if (quarantine.tooLarge) {
        // 1 件で隔離の合計バイト数の上限を超えるため、本文を持たない履歴へ
        // 記録し、同じ応答を再試行し続けないようキューから取り除いた
        return (
          removed: true,
          event: (
            type: ProxyEventType.requestDropped,
            data: <String, dynamic>{
              'statusCode': statusCode,
              'dropReason': _quarantineTooLargeDropReason,
            },
          ),
        );
      }

      final quarantineId = quarantine.quarantineId;
      if (quarantineId == null) {
        return (removed: false, event: null);
      }

      // キューからは、隔離した直後に隔離のロックの中で取り除いている
      return (
        removed: true,
        event: (
          type: ProxyEventType.requestQuarantined,
          data: <String, dynamic>{
            'quarantineId': quarantineId,
            'statusCode': statusCode,
            'reason': reason,
          },
        ),
      );
    }

    // 履歴を残してから取り除き、キューから消えたのに記録が無い状態を作らない
    final recorded = await _recordDroppedRequest(
      data,
      statusCode: statusCode,
      dropReason: reason,
      errorMessage: errorMessage,
    );
    if (!recorded) {
      return (removed: false, event: null);
    }
    await box.delete(key);
    return (
      removed: true,
      event: (
        type: ProxyEventType.requestDropped,
        data: <String, dynamic>{
          'statusCode': statusCode,
          'dropReason': reason,
        },
      ),
    );
  }

  /// ステータスコードが、認証が必要を示すものとして設定されているかを返します。
  ///
  /// [statusCode] 上流が返したステータスコード。
  ///
  /// Returns: [ProxyConfig.authRequiredStatusCodes] に含まれる場合は `true`。
  bool _isAuthRequiredStatusCode(int statusCode) =>
      _config?.authRequiredStatusCodes.contains(statusCode) ?? false;

  /// 認証が必要との応答を受けて、キューの送信を一時停止します。
  ///
  /// 送信を始めた後に再開の契機が起きていた場合は、古いセッションで送った
  /// 要求の応答とみなして一時停止しません。要求はキューに残り、次の周回で
  /// 新しいセッションで送ります。既に一時停止している場合は何もしません。
  ///
  /// [key] 一時停止の原因になった要求のキュー上のキー。
  /// [data] その要求のキューデータ。
  /// [statusCode] 上流が返したステータスコード。
  /// [authResumeGeneration] 送信を始めたときの [_authResumeGeneration]。
  void _pauseQueueForAuthentication(
    Object key,
    Map data, {
    required int statusCode,
    required int authResumeGeneration,
  }) {
    if (authResumeGeneration != _authResumeGeneration ||
        _queuePauseReason != null) {
      return;
    }

    _queuePauseReason = QueuePauseReason.authenticationRequired;
    _pausedQueueKey = key;
    _pausedStatusCode = statusCode;
    _emitEvent(
      ProxyEventType.authenticationRequired,
      data['url'] as String? ?? '',
      {
        'statusCode': statusCode,
        'idempotencyKey': data['idempotencyKey'],
        'queueId': key,
      },
    );
  }

  /// キューの一時停止を解除します。送信は始めません。
  void _clearQueuePause() {
    _queuePauseReason = null;
    _pausedQueueKey = null;
    _pausedStatusCode = null;
  }

  /// 再開の契機が起きたことを記録し、一時停止していればキューの送信を
  /// 再開します。
  void _resumeQueueAfterAuthentication() {
    _authResumeGeneration++;
    if (_queuePauseReason == null) {
      return;
    }

    _clearQueuePause();
    // ignore: discarded_futures
    _drainQueue();
  }

  /// パスが、別 origin の中継ではない [ProxyConfig.authResumePaths] の
  /// ログインかどうかを返します。
  ///
  /// [path] 要求のパス。
  ///
  /// Returns: ログインのパスの場合は `true`。
  bool _isSignInPath(String path) {
    if (_authResumePatterns.isEmpty) {
      return false;
    }

    // 照合対象はパスのみのため、クエリとフラグメントを落とす
    final pathOnly = path.split('?').first.split('#').first;
    // 別 origin のログインでは、設定済み origin のセッションは変わらない
    if (_isMirroredOriginPath(
        pathOnly.startsWith('/') ? pathOnly : '/$pathOnly')) {
      return false;
    }
    return _authResumePatterns.any((pattern) => pattern.matches(pathOnly));
  }

  /// ログインの要求が成功した場合に、持ち主を決めて、一時停止したキューを
  /// 再開します。
  ///
  /// [ProxyConfig.authResumePaths] に一致するパスで、上流が 2xx か 3xx を
  /// 返した場合が対象です。応答の Cookie は保存した後に呼び出します。
  /// 別 origin の中継（[ProxyConfig.mirroredOrigins]）のパスは照合しません。
  ///
  /// [ProxyConfig.queueOwnerResolver] がある場合は、先に持ち主を決めて
  /// 保存します。判定関数が例外を投げた場合と、持ち主を決める途中で失敗した
  /// 場合は、正体の分からない持ち主としてキューを
  /// [QueuePauseReason.ownerUnresolved] で一時停止し、再開しません。
  /// 判定関数が `null` を返した場合、その一時停止は解きません。例外は
  /// 送出しません。
  ///
  /// [request] ログインの要求。
  /// [requestBody] 読み取り済みの要求本文。read 系の要求では `null`。
  /// [statusCode] 上流が返したステータスコード。
  /// [responseHeaders] 上流の応答ヘッダ。
  /// [responseBody] 解凍した上流の応答本文。
  /// [cookieWriteGeneration] ロックに入ったときの
  ///   [_outOfLockCookieWriteGeneration]。持ち主を決める前と再開する前に
  ///   比べ、変わっていれば（ロックの外で別の Cookie が書かれていれば）
  ///   持ち主を決めずに [QueuePauseReason.ownerUnresolved] で一時停止します。
  ///   `null` の場合は比べません。
  Future<void> _handleSignInResponse(
    shelf.Request request, {
    required List<int>? requestBody,
    required int statusCode,
    required Map<String, String> responseHeaders,
    required List<int> responseBody,
    int? cookieWriteGeneration,
  }) async {
    if (statusCode < 200 ||
        statusCode >= 400 ||
        !_isSignInPath(request.url.path)) {
      return;
    }

    /// ロックの外で Cookie が書かれたかどうかを返す。
    bool cookiesWrittenOutOfLock() =>
        cookieWriteGeneration != null &&
        cookieWriteGeneration != _outOfLockCookieWriteGeneration;

    final resolver = _config?.queueOwnerResolver;
    if (resolver != null) {
      final eventUrl = request.url.toString();
      await _storageTestHooks?.beforeQueueOwnerDecided?.call();
      if (cookiesWrittenOutOfLock()) {
        await _pauseQueueForUnresolvedOwner();
        return;
      }
      try {
        final resolved = _resolveQueueOwner(
          resolver,
          QueueOwnerContext(
            method: request.method,
            path: '/${request.url.path}',
            queryParameters: _tryReadQueryParameters(request.url),
            requestHeaders: request.headers,
            requestBody: _unmodifiableBytes(requestBody ?? const <int>[]),
            statusCode: statusCode,
            responseHeaders: Map.unmodifiable(responseHeaders),
            responseBody: _unmodifiableBytes(responseBody),
          ),
          eventUrl: eventUrl,
        );
        if (resolved.unresolved) {
          await _pauseQueueForUnresolvedOwner();
          return;
        }

        final owner = resolved.owner;
        if (owner == null) {
          // 判定できない場合の一時停止は、持ち主が決まるまで解かない
          if (_queuePauseReason == QueuePauseReason.ownerUnresolved) {
            return;
          }
        } else {
          _currentQueueOwner = owner;
          if (!await _persistQueueOwner()) {
            // 保存できないと、起動し直した後に前の持ち主として送ってしまう
            await _pauseQueueForUnresolvedOwner();
            return;
          }
        }
        if (cookiesWrittenOutOfLock()) {
          // 持ち主を保存する間に、別の利用者の Cookie が書かれた
          await _pauseQueueForUnresolvedOwner();
          return;
        }
      } catch (e) {
        // どこで失敗しても、新しいセッションで前の持ち主の要求を送らない
        _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
          'phase': 'queueOwnerResolve',
          'error': e.runtimeType.toString(),
        });
        await _pauseQueueForUnresolvedOwner();
        return;
      }
    }

    _resumeQueueAfterAuthentication();
  }

  /// 要求のクエリパラメータを読み取ります。
  ///
  /// [uri] 要求の URL。
  ///
  /// Returns: クエリパラメータ。`%` の表記が壊れていて読めない場合は空。
  Map<String, String> _tryReadQueryParameters(Uri uri) {
    try {
      return uri.queryParameters;
    } on FormatException {
      return const {};
    } on ArgumentError {
      return const {};
    }
  }

  /// 判定関数が書き換えても、WebView へ返す本文が変わらないよう包みます。
  ///
  /// [bytes] 包むバイト列。
  ///
  /// Returns: 書き換えられないバイト列。
  List<int> _unmodifiableBytes(List<int> bytes) => bytes is Uint8List
      ? bytes.asUnmodifiableView()
      : List<int>.unmodifiable(bytes);

  /// 正体の分からない持ち主がログインしたものとして、キューを止めます。
  ///
  /// 前の持ち主の要求を新しいセッションで送らないよう、現在の持ち主を
  /// 毎回異なる値にして保存し、[QueuePauseReason.ownerUnresolved] で
  /// 一時停止します。保存に失敗しても一時停止は続けます。
  Future<void> _pauseQueueForUnresolvedOwner() async {
    _currentQueueOwner =
        '$_unresolvedQueueOwnerPrefix${_generateUnresolvedOwnerToken()}';
    _authResumeGeneration++;
    _clearQueuePause();
    _queuePauseReason = QueuePauseReason.ownerUnresolved;
    await _persistQueueOwner();
  }

  /// [ProxyConfig.queueOwnerResolver] を呼び出し、持ち主の HMAC を返します。
  ///
  /// 例外を投げた場合と、鍵が無く HMAC を作れない場合は、判定できなかった
  /// ものとして扱い、[ProxyEventType.errorOccurred]
  /// （`phase: queueOwnerResolve`）で知らせます。例外の文字列には本文の
  /// 抜粋が入り得るため、イベントには例外の型の名前だけを載せます。
  ///
  /// [resolver] 判定関数。
  /// [context] ログインの要求と応答。
  /// [eventUrl] イベントに載せる要求の URL。
  ///
  /// Returns: 持ち主の HMAC（判定関数が `null` か空文字列を返した場合は
  ///   `null`）と、判定できなかったかどうか。
  ({String? owner, bool unresolved}) _resolveQueueOwner(
    QueueOwnerResolver resolver,
    QueueOwnerContext context, {
    required String eventUrl,
  }) {
    final String? identifier;
    try {
      identifier = resolver(context);
    } catch (e) {
      _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
        'phase': 'queueOwnerResolve',
        'error': e.runtimeType.toString(),
      });
      return (owner: null, unresolved: true);
    }

    if (identifier == null || identifier.isEmpty) {
      return (owner: null, unresolved: false);
    }

    final key = _storageEncryptionKey;
    if (key == null) {
      _emitEvent(ProxyEventType.errorOccurred, eventUrl, {
        'phase': 'queueOwnerResolve',
        'error': 'storage encryption key is not available',
      });
      return (owner: null, unresolved: true);
    }
    return (owner: _queueOwnerDigest(identifier, key), unresolved: false);
  }

  /// 持ち主の識別子から、保存する HMAC を作ります。
  ///
  /// 暗号化に使う鍵をそのまま使わず、用途ごとに分けた鍵で HMAC を作ります。
  ///
  /// [identifier] 持ち主の識別子。
  /// [key] 保存領域の暗号化鍵。
  ///
  /// Returns: HMAC-SHA256 を 16 進数で表した文字列。
  String _queueOwnerDigest(String identifier, List<int> key) {
    final ownerKey =
        Hmac(sha256, key).convert(utf8.encode(_queueOwnerHmacLabel)).bytes;
    return Hmac(sha256, ownerKey).convert(utf8.encode(identifier)).toString();
  }

  /// 持ち主の記録に付けるタグを作ります。
  ///
  /// ポート設定 Box は暗号化しないため、持ち主、鍵の指紋、ログインを転送中
  /// かどうかを書き換えられたことを、保存領域の暗号化鍵から導出した鍵の
  /// HMAC で検出します。
  ///
  /// [owner] 現在の持ち主。分からない場合は `null`。
  /// [keyId] 鍵の指紋（[_queueOwnerKeyId]）。
  /// [signInPending] ログインを転送中かどうか。
  /// [key] 保存領域の暗号化鍵。
  ///
  /// Returns: HMAC-SHA256 を 16 進数で表した文字列。
  String _queueOwnerRecordTag({
    required String? owner,
    required String keyId,
    required bool signInPending,
    required List<int> key,
  }) {
    final tagKey =
        Hmac(sha256, key).convert(utf8.encode(_queueOwnerTagLabel)).bytes;
    // 持ち主は 16 進数か `unresolved:` で始まる値で改行を含まないため、
    // 改行で区切れば項目の境目は曖昧にならない
    final message = '${owner ?? ''}\n$keyId\n${signInPending ? 1 : 0}';
    return Hmac(sha256, tagKey).convert(utf8.encode(message)).toString();
  }

  /// タグを付けた持ち主の記録を作ります。
  ///
  /// [owner] 現在の持ち主。分からない場合は `null`。
  /// [signInPending] ログインを転送中かどうか。
  /// [key] 保存領域の暗号化鍵。
  ///
  /// Returns: ポート設定 Box へ保存する値。
  Map<String, Object> _buildQueueOwnerRecord({
    required String? owner,
    required bool signInPending,
    required List<int> key,
  }) {
    final keyId = _queueOwnerKeyId(key);
    return {
      if (owner != null) 'owner': owner,
      'keyId': keyId,
      'signInPending': signInPending,
      'tag': _queueOwnerRecordTag(
        owner: owner,
        keyId: keyId,
        signInPending: signInPending,
        key: key,
      ),
    };
  }

  /// 正体の分からない持ち主に付ける、毎回異なる値を作ります。
  ///
  /// Returns: 16 バイトの乱数を 16 進数で表した文字列。
  String _generateUnresolvedOwnerToken() {
    final random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// 保存した持ち主がどの鍵で作ったものかを示す値を返します。
  ///
  /// [key] 保存領域の暗号化鍵。
  ///
  /// Returns: 鍵から作った HMAC の先頭 16 文字。
  String _queueOwnerKeyId(List<int> key) => Hmac(sha256, key)
      .convert(utf8.encode(_queueOwnerKeyIdLabel))
      .toString()
      .substring(0, 16);

  /// 現在の持ち主と、ログインを転送中かどうかをポート設定 Box に保存します。
  ///
  /// ログインを転送中であることも残し、Cookie を保存してから持ち主を
  /// 保存するまでの間にアプリが終了した場合に、起動し直した後で前の持ち主
  /// として送らないようにします（[_loadPersistedQueueOwner]）。
  ///
  /// 保存領域が使えない場合と失敗した場合は [ProxyEventType.errorOccurred]
  /// （`phase: queueOwnerPersist`）で知らせます。ただし停止した後に保存領域が
  /// 使えない場合は知らせません。メモリ上の値は変えません。
  ///
  /// Returns: 保存した場合は `true`。保存領域が使えない場合と、失敗した
  ///   場合は `false`。
  Future<bool> _persistQueueOwner() async {
    final box = _portPreferenceBox;
    final key = _storageEncryptionKey;
    if (box == null || !box.isOpen || key == null) {
      // 停止で閉じた後は、転送中のログインが終わっても知らせない。転送中で
      // あることは保存したまま残り、次の起動で安全な側に扱われる
      if (_isRunning) {
        _emitEvent(ProxyEventType.errorOccurred, '', {
          'phase': 'queueOwnerPersist',
          'error': 'storage is not available',
        });
      }
      return false;
    }

    try {
      await box.put(
        _queueOwnerStorageKey,
        _buildQueueOwnerRecord(
          owner: _currentQueueOwner,
          signInPending: _queueOwnerGateCount > 0,
          key: key,
        ),
      );
      await box.put(_queueOwnerTaggedMarkerKey, true);
      await _compactPortPreferenceBox(box);
      return true;
    } catch (e) {
      _emitEvent(ProxyEventType.errorOccurred, '', {
        'phase': 'queueOwnerPersist',
        'error': e.runtimeType.toString(),
      });
      return false;
    }
  }

  /// 保存した現在の持ち主を読み込みます。
  ///
  /// 別の鍵で作った値は、別の持ち主と取り違えないよう捨てます。ログインを
  /// 転送している途中で終了していた場合は、Cookie だけが新しい利用者に
  /// なっている可能性があるため、正体の分からない持ち主として扱います。
  ///
  /// 記録のタグ（[_queueOwnerRecordTag]）が合わない場合と、タグを付けて
  /// 保存した後なのにタグが無い場合は、書き換えられたものとして、正体の
  /// 分からない持ち主として扱い、信頼できなかったことを返します。タグの
  /// 無い 0.25.0 の記録は、タグを付けて保存したことが無い場合に限り 1 回
  /// だけ受け入れ、タグを付けて保存し直します。捨てる処理や保存に失敗しても、
  /// 起動は止めません。
  ///
  /// [box] ポート設定 Box。
  /// [key] 保存領域の暗号化鍵。
  ///
  /// Returns: 現在の持ち主（保存されていない場合と捨てた場合は `null`）と、
  ///   記録が信頼できなかったかどうか。
  Future<({String? owner, bool untrusted})> _loadPersistedQueueOwner(
    Box box,
    List<int> key,
  ) async {
    final stored = box.get(_queueOwnerStorageKey);
    if (stored is Map && stored['keyId'] == _queueOwnerKeyId(key)) {
      final storedOwner = stored['owner'];
      final owner = storedOwner is String ? storedOwner : null;
      final signInPending = stored['signInPending'] == true;
      final tag = stored['tag'];
      final bool trusted;
      if (tag == null) {
        // タグを付けて保存した後にタグの無い記録があるのは、書き換えられた場合
        trusted = box.get(_queueOwnerTaggedMarkerKey) != true &&
            (storedOwner == null || owner != null);
      } else {
        trusted = tag ==
            _queueOwnerRecordTag(
              owner: owner,
              keyId: _queueOwnerKeyId(key),
              signInPending: signInPending,
              key: key,
            );
      }

      if (!trusted || signInPending) {
        final unresolvedOwner =
            '$_unresolvedQueueOwnerPrefix${_generateUnresolvedOwnerToken()}';
        await _saveLoadedQueueOwner(box, unresolvedOwner, key);
        return (owner: unresolvedOwner, untrusted: !trusted);
      }
      if (tag == null) {
        // 0.25.0 の記録は、タグを付けて保存し直し、次からはタグで確かめる
        await _saveLoadedQueueOwner(box, owner, key);
      }
      return (owner: owner, untrusted: false);
    }
    if (stored != null) {
      try {
        await box.delete(_queueOwnerStorageKey);
        await _compactPortPreferenceBox(box);
      } catch (_) {
        // 鍵が合わない値は読み込むたびに捨てるため、残っても害は無い
      }
    }
    return (owner: null, untrusted: false);
  }

  /// 起動時に決めた持ち主を、タグを付けてポート設定 Box へ保存します。
  ///
  /// 失敗しても起動は止めません。保存できなかった場合は、次の起動でも同じ
  /// 記録から同じ判定をやり直します。
  ///
  /// [box] ポート設定 Box。
  /// [owner] 保存する持ち主。分からない場合は `null`。
  /// [key] 保存領域の暗号化鍵。
  Future<void> _saveLoadedQueueOwner(
    Box box,
    String? owner,
    List<int> key,
  ) async {
    try {
      await box.put(
        _queueOwnerStorageKey,
        _buildQueueOwnerRecord(owner: owner, signInPending: false, key: key),
      );
      await box.put(_queueOwnerTaggedMarkerKey, true);
    } catch (_) {
      // 次の起動でも同じ記録から判定し直す
      return;
    }
    await _compactPortPreferenceBox(box);
  }

  /// 持ち主の記録を書き換えた後に、ポート設定 Box を圧縮します。
  ///
  /// ポート設定 Box は暗号化しないため、前の持ち主の記録（HMAC）が論理削除の
  /// フレームとしてファイルに残る期間を短くします。フラッシュ上の物理的な
  /// 消去は保証しません。記録は保存済みのため、圧縮に失敗しても知らせず、
  /// 次の書き換えで圧縮し直します。
  ///
  /// [box] ポート設定 Box。
  Future<void> _compactPortPreferenceBox(Box box) async {
    try {
      await box.compact();
    } catch (_) {
      // 記録は保存済みのため、次の書き換えで圧縮し直す
    }
  }

  /// 起動時に、持ち主が分からないまま送らないようキューを一時停止します。
  ///
  /// [ProxyConfig.queueOwnerResolver] がある場合だけ判定します。記録のタグが
  /// 合わなかった場合と、持ち主を記録した要求がキューにあるのに現在の
  /// 持ち主の記録が無い場合（記録を消された場合など）は、
  /// [ProxyEventType.errorOccurred]（`phase: queueOwnerLoad`、`reason` は
  /// `tagMismatch` か `recordMissing`）を発行し、
  /// [QueuePauseReason.ownerUnresolved] で一時停止します。
  ///
  /// 現在の持ち主が正体の分からない持ち主で、別の持ち主の要求がキューに
  /// ある場合も、イベントを発行せずに同じく一時停止します（理由を問いません）。
  /// 一時停止はメモリ上だけに持つため、起動し直すたびに判定し、前の持ち主の
  /// 要求を `owner_changed` で移さないようにします。
  Future<void> _pauseQueueIfOwnerRecordUntrusted() async {
    final untrusted = _queueOwnerRecordUntrusted;
    _queueOwnerRecordUntrusted = false;
    if (_config?.queueOwnerResolver == null) {
      return;
    }

    final String reason;
    if (untrusted) {
      reason = 'tagMismatch';
    } else if (_currentQueueOwner == null && _hasQueuedRequestWithOwner()) {
      reason = 'recordMissing';
    } else {
      final currentOwner = _currentQueueOwner;
      if (currentOwner != null &&
          currentOwner.startsWith(_unresolvedQueueOwnerPrefix) &&
          _hasQueuedRequestWithOwner(except: currentOwner)) {
        // 正体の分からない持ち主のまま起動し直した場合も、前の持ち主の
        // 要求を捨てないよう、持ち主が決まるまで止める
        _authResumeGeneration++;
        _clearQueuePause();
        _queuePauseReason = QueuePauseReason.ownerUnresolved;
      }
      return;
    }
    _emitEvent(ProxyEventType.errorOccurred, '', {
      'phase': 'queueOwnerLoad',
      'reason': reason,
    });
    await _pauseQueueForUnresolvedOwner();
  }

  /// 持ち主を記録した要求がキューにあるかどうかを返します。
  ///
  /// [except] 指定した場合、この持ち主の要求は数えません。
  ///
  /// Returns: 暗号化キューに持ち主を記録した要求が 1 件でもあれば `true`。
  bool _hasQueuedRequestWithOwner({String? except}) {
    final box = _queueBox;
    if (box == null || !box.isOpen) {
      return false;
    }
    for (final data in box.values) {
      if (data is Map) {
        final owner = data[_queueOwnerField];
        if (owner is String && owner != except) {
          return true;
        }
      }
    }
    return false;
  }

  /// ログインの要求であれば、キューから新しく送るのを止めます。
  ///
  /// [ProxyConfig.queueOwnerResolver] が無い場合は止めません。
  ///
  /// [path] 要求のパス。
  ///
  /// Returns: 止めた場合は `true`。その場合は、ログインを転送中であることを
  ///   [_persistQueueOwner] で保存してから転送し、最後に
  ///   [_leaveQueueOwnerGate] を呼び出す必要があります。
  bool _enterQueueOwnerGateIfSignIn(String path) {
    if (_config?.queueOwnerResolver == null || !_isSignInPath(path)) {
      return false;
    }
    _queueOwnerGateCount++;
    _queueOwnerGateGeneration++;
    return true;
  }

  /// [_enterQueueOwnerGateIfSignIn] で止めた送信を戻し、転送中のログインが
  /// 無くなれば、そのことを保存してから送信を始めます。
  Future<void> _leaveQueueOwnerGate() async {
    _queueOwnerGateCount--;
    if (_queueOwnerGateCount == 0) {
      await _persistQueueOwner();
      // ignore: discarded_futures
      _drainQueue();
    }
  }

  /// [generation] の時点より後にログインの転送が始まったか、転送中かを
  /// 返します。
  ///
  /// [generation] 送信を始めたときの [_queueOwnerGateGeneration]。
  ///
  /// Returns: 始まった場合と転送中の場合は `true`。
  bool _isQueueOwnerGateRaisedSince(int generation) =>
      _queueOwnerGateCount > 0 || _queueOwnerGateGeneration != generation;

  /// キューに保存した送信先が、現在の設定で送ってよい origin かどうかを
  /// 返します。
  ///
  /// [uri] 保存した絶対 URL。
  ///
  /// Returns: 設定済み origin と scheme・host・実効ポートが一致する場合は
  ///   `true`。
  bool _isQueuedRequestOriginAllowed(Uri uri) {
    // 中継経路は更新系を受け付けないため、中継先の URL はキューに入らない。
    // 旧 origin を mirroredOrigins に入れた運用で、旧 origin へ送らないよう
    // 例外は設けない
    return _isSameOriginAsConfiguredOrigin(uri);
  }

  /// 要求の持ち主が現在の持ち主と違うかどうかを返します。
  ///
  /// [ProxyConfig.queueOwnerResolver] が無い場合と、どちらかが分からない
  /// 場合は、違わないものとします。
  ///
  /// [data] 要求のキューデータ。
  ///
  /// Returns: 違う場合は `true`。
  bool _isQueueOwnerChanged(Map data) {
    if (_config?.queueOwnerResolver == null) {
      return false;
    }
    final itemOwner = data[_queueOwnerField];
    final currentOwner = _currentQueueOwner;
    return itemOwner is String &&
        currentOwner != null &&
        itemOwner != currentOwner;
  }

  /// [stopGeneration] の時点より後に [stop] を始めたか、停止しているか
  /// どうかを返します。
  ///
  /// [stopGeneration] 判定の基準にする [_stopGeneration]。
  ///
  /// Returns: 停止の途中か停止している場合と、その後に起動し直した場合は
  ///   `true`。
  bool _isStoppedSince(int stopGeneration) =>
      _isStopping ||
      _isClosingStorage ||
      !_isRunning ||
      _stopGeneration != stopGeneration;

  /// キューから送った要求の応答の `Set-Cookie` を Cookie Jar へ保存します。
  ///
  /// 受け入れ規則は通常の転送と同じです（[_storeResponseCookies]）。送信先は
  /// 設定済み origin に限るため、中継先の応答としては扱いません。
  ///
  /// 次の場合は保存せず、`Set-Cookie` ごとに `errorOccurred`
  /// （`operation: cookieSave`）で知らせます。送信を始めた時点のセッションの
  /// Cookie で、その後の Cookie Jar を書き換えないためです。
  ///
  /// * 送信を始めた後に [clearCookies] か [restoreCookies] が呼ばれた場合
  ///   （`reason: cookieJarReset`）。
  /// * [ProxyConfig.queueOwnerResolver] を設定していて、送信を始めた後に
  ///   ログインの転送が始まったか、まだ終わっていない場合
  ///   （`reason: signInInProgress`）。ログインとの順番待ち
  ///   （[_queueOwnerLock]）を上限時間内に取得できない場合も同じです。
  /// * [ProxyConfig.queueOwnerResolver] を設定していて、要求の持ち主が
  ///   現在の持ち主と違う場合（`reason: queueOwnerChanged`）。
  ///
  /// 送信を始めた後に [stop] を呼んだ場合は、起動し直した後も含めて保存せず、
  /// 知らせもしません（[_stopGeneration] で判定します）。順番待ちを待つ前、
  /// 取得した後、1 件ごとの保存の前に確かめます。閉じた保存領域を開き直して
  /// 書かないためです。
  ///
  /// 保存しないと決まっている場合は、順番待ちを待たずに知らせます。
  ///
  /// 順番待ちを取得できない場合の扱いは、防御のためのものです。ログインと
  /// [restoreCookies] は順番待ちを持つ間ずっと `signInInProgress` か
  /// `cookieJarReset` に当たるため、通常は順番待ちを待つ前の判定で保存しない
  /// と決まります。
  ///
  /// [data] 送った要求のキューデータ。
  /// [requestUri] 送った要求の送信先。
  /// [setCookieHeaders] 上流が返した `Set-Cookie` の値の一覧。
  /// [queueOwnerGateGeneration] 送信を始めたときの
  ///   [_queueOwnerGateGeneration]。
  /// [cookieJarResetGeneration] 送信を始めたときの
  ///   [_cookieJarResetGeneration]。
  /// [stopGeneration] 送信を始めたときの [_stopGeneration]。
  ///
  /// Returns: すべての `Set-Cookie` を処理し終えると完了する Future。
  Future<void> _storeQueuedResponseCookies(
    Map data, {
    required Uri requestUri,
    required List<String> setCookieHeaders,
    required int queueOwnerGateGeneration,
    required int cookieJarResetGeneration,
    required int stopGeneration,
  }) async {
    if (setCookieHeaders.isEmpty || _isStoppedSince(stopGeneration)) {
      return;
    }
    await _storageTestHooks?.beforeQueuedResponseCookiesStored?.call();
    if (_isStoppedSince(stopGeneration)) {
      return;
    }

    final usesQueueOwner = _config?.queueOwnerResolver != null;

    /// 保存しない理由を返す。保存する場合は `null`。
    String? skipReason() {
      if (_cookieJarResetGeneration != cookieJarResetGeneration) {
        return cookieSaveReasonCookieJarReset;
      }
      if (usesQueueOwner &&
          _isQueueOwnerGateRaisedSince(queueOwnerGateGeneration)) {
        return cookieSaveReasonSignInInProgress;
      }
      if (_isQueueOwnerChanged(data)) {
        return cookieSaveReasonQueueOwnerChanged;
      }
      return null;
    }

    Future<void> store(String? Function() reason) => _storeResponseCookies(
          requestUri: requestUri,
          setCookieHeaders: setCookieHeaders,
          fromMirroredOrigin: false,
          skipReason: reason,
          // 保存の途中で停止が始まった場合は、残りを知らせずに打ち切る
          abort: () => _isStoppedSince(stopGeneration),
        );

    // 保存しないと決まっている場合は、順番待ちを待たずに知らせる
    if (!usesQueueOwner || skipReason() != null) {
      await store(skipReason);
      return;
    }

    // ログインの Cookie の保存と持ち主の決定の間に割り込まないよう、同じ
    // 順番待ちの中で判定して保存する
    try {
      await _queueOwnerLock.synchronized(
        () async {
          // 待つ間に停止が始まった場合は、閉じる保存領域へ書かない
          if (_isStoppedSince(stopGeneration)) {
            return;
          }
          await store(skipReason);
        },
        timeout: _storageLockTimeout,
      );
    } on TimeoutException {
      // 順番待ちを持つログインや復元が終わらないため、前のセッションの
      // Cookie とみなして保存しない
      await store(() => skipReason() ?? cookieSaveReasonSignInInProgress);
    }
  }

  /// キューされたリクエストを上流サーバに送信します。
  ///
  /// キューデータからHTTPリクエストを再構築し、
  /// 上流サーバに送信して成功判定を行います。
  ///
  /// 2xx と 303（See Other。上流が処理し、結果を別の場所で示す）を成功と
  /// みなします。リダイレクトはたどりません。たどると、POST への 303 を
  /// `dart:io` が GET で転送先へたどり、転送先の状態コードで判定してしまう
  /// ためです。[ProxyConfig.authRequiredStatusCodes] に含まれる状態コードは
  /// 成功とみなしません。
  ///
  /// 4xx は取り除く対象ですが、408 と 429 は再試行の対象にし、
  /// `Retry-After` を返します。
  ///
  /// 本文を送る直前に、送信を始めた後でログインの転送が始まっていないかを
  /// 確かめます。始まっていた場合は送らずに中断し、`deferred` を返します。
  /// ログインの応答の Cookie で、持ち主を決める前に送らないためです。
  ///
  /// 保存した絶対 URL の scheme・host・実効ポートが、現在の設定済み origin
  /// と一致しない場合は（[ProxyConfig.mirroredOrigins] に含まれていても）、
  /// 送らずに取り除く対象として返します（理由は `origin_changed`、
  /// ステータスコードは `0`）。相対 URL で保存した旧データは、従来どおり
  /// 現在の origin を補って送ります。
  ///
  /// 取り除く応答では、[ProxyConfig.quarantineResponseBodyMaxBytes] が 0 より
  /// 大きければ、本文の先頭を読み取って返します。
  ///
  /// [data] キューデータ。
  /// [queueOwnerGateGeneration] 送信を始めたときの
  ///   [_queueOwnerGateGeneration]。
  ///
  /// Returns: 成否、取り除くかどうか、上流が返したステータスコード、
  ///   取り除く理由、エラーメッセージ、`Retry-After` が示す送信時刻、
  ///   送らずに中断したかどうか、応答本文の先頭（残さない場合は `null`）。
  Future<
      ({
        bool success,
        bool shouldDrop,
        int statusCode,
        String? dropReason,
        String? errorMessage,
        DateTime? retryAfter,
        bool deferred,
        String? responseBodyPreview,
      })> _sendQueuedRequest(
    Map data, {
    required int queueOwnerGateGeneration,
  }) async {
    if (_config?.origin.isEmpty ?? true) {
      return (
        success: false,
        shouldDrop: false,
        statusCode: 0,
        dropReason: null,
        errorMessage: 'No upstream origin configured',
        retryAfter: null,
        deferred: false,
        responseBodyPreview: null,
      );
    }

    final url = data['url'] as String;
    final method = data['method'] as String;
    final headers = Map<String, String>.from(data['headers'] as Map? ?? {});
    final body = data['body'] as List<int>? ?? [];
    final idempotencyKey = data['idempotencyKey'] as String?;

    // 既に上流へ届いたことが分かっている場合は送り直さない
    if (idempotencyKey != null && _isIdempotencyKeyCompleted(idempotencyKey)) {
      return (
        success: true,
        shouldDrop: false,
        statusCode: HttpStatus.ok,
        dropReason: null,
        errorMessage: null,
        retryAfter: null,
        deferred: false,
        responseBodyPreview: null,
      );
    }

    final client = _getOrCreateHttpClient();

    // 応答を待つ間に Cookie Jar が作り直されたかを、応答の Set-Cookie を
    // 保存する前に判定するため控える
    final cookieJarResetGeneration = _cookieJarResetGeneration;
    final stopGeneration = _stopGeneration;

    // 転送と同じく、再送 1 回あたりの待ち時間を締め切りで抑える
    final deadline =
        DateTime.now().add(_config?.requestTimeout ?? _defaultRequestTimeout);

    try {
      Uri uri = Uri.parse(url);

      // 互換性: 旧キューデータが相対URLだった場合は origin を付与
      if (!uri.isAbsolute) {
        if (_config?.origin.isEmpty ?? true) {
          return (
            success: false,
            shouldDrop: false,
            statusCode: 0,
            dropReason: null,
            errorMessage: 'No upstream origin configured',
            retryAfter: null,
            deferred: false,
            responseBodyPreview: null,
          );
        }

        uri = _buildUpstreamUriFromParts(path: url);
      } else if (!_isQueuedRequestOriginAllowed(uri)) {
        // 設定の origin が変わった後に、前の送信先へ要求と Cookie を送らない
        return (
          success: false,
          shouldDrop: true,
          statusCode: 0,
          dropReason: _originChangedDropReason,
          errorMessage: 'Queue origin changed',
          retryAfter: null,
          deferred: false,
          responseBodyPreview: null,
        );
      }
      final request =
          await client.openUrl(method, uri).timeout(_remainingUntil(deadline));
      // 3xx は上流の応答として判定し、転送先の応答と取り違えない
      request.followRedirects = false;

      await _applyQueuedRequestHeaders(
        request,
        upstreamUri: uri,
        requestHeaders: headers,
      );

      // 再送のたびに同じキーを送り、上流側で重複を判別できるようにする
      if (idempotencyKey != null) {
        request.headers.set(
          _config?.idempotencyHeaderName ?? _defaultIdempotencyHeaderName,
          idempotencyKey,
        );
      }

      // 初回転送と同じ値を送り、受け付けた時点を上流へ伝える
      _applyAcceptedAtHeader(request, _resolveQueuedAcceptedAt(data));

      // 最初の転送と見分けられるよう、キューからの送信であることを伝える
      _applyReplayHeader(request);

      await _storageTestHooks?.beforeQueuedRequestSent?.call();

      // ヘッダを組み立てる間にログインが始まった場合は、新しいセッションの
      // Cookie を付けた可能性があるため、何も送らずに中断する
      if (_config?.queueOwnerResolver != null &&
          _isQueueOwnerGateRaisedSince(queueOwnerGateGeneration)) {
        request.abort();
        return (
          success: false,
          shouldDrop: false,
          statusCode: 0,
          dropReason: null,
          errorMessage: null,
          retryAfter: null,
          deferred: true,
          responseBodyPreview: null,
        );
      }

      if (body.isNotEmpty && method != 'GET') {
        request.add(body);
      }

      final response = await request.close().timeout(_remainingUntil(deadline));

      // 上流がステータス行を返した時点で到達可能と判定する（4xx / 5xx でもサーバは生きている）
      _recordUpstreamSuccess();

      final statusCode = response.statusCode;
      final willDrop = statusCode >= 400 &&
          statusCode < 500 &&
          !_retryableClientErrorStatusCodes.contains(statusCode) &&
          !_isAuthRequiredStatusCode(statusCode);

      // 本文を読み捨てないと接続が解放されず、後続の再送が空き待ちで止まる。
      // 取り除く応答は、理由を確かめられるよう本文の先頭を残す
      final responseBodyPreview =
          willDrop ? await _readResponseBodyPreview(response, deadline) : null;
      if (responseBodyPreview == null) {
        await _drainResponse(response, deadline);
      }

      // 2xx と 303 を成功とみなす（認証が必要として指定した状態コードを除く）
      final succeeded = (statusCode >= 200 && statusCode < 300 ||
              statusCode == HttpStatus.seeOther) &&
          !_isAuthRequiredStatusCode(statusCode);

      // 上流へ届いたことは、Cookie の保存を待たずに記録する。保存の順番待ちの
      // 間に停止しても、次の起動で送り直さないため
      if (succeeded && idempotencyKey != null) {
        await _recordIdempotencyKey(idempotencyKey);
      }

      // 通常の転送と同じく、応答の Set-Cookie を Cookie Jar へ保存する。
      // 上流がセッションを作り直した場合に、次の要求で新しい Cookie を送る
      await _storeQueuedResponseCookies(
        data,
        requestUri: uri,
        setCookieHeaders: ResponseHeaderSnapshot.fromHttpHeaders(
          response.headers,
        ).setCookieHeaders,
        queueOwnerGateGeneration: queueOwnerGateGeneration,
        cookieJarResetGeneration: cookieJarResetGeneration,
        stopGeneration: stopGeneration,
      );

      if (succeeded) {
        return (
          success: true,
          shouldDrop: false,
          statusCode: statusCode,
          dropReason: null,
          errorMessage: null,
          retryAfter: null,
          deferred: false,
          responseBodyPreview: null,
        );
      }

      // 408 と 429 は一時的な状態のため、取り除かずに再試行する
      if (statusCode >= 400 &&
          statusCode < 500 &&
          !_retryableClientErrorStatusCodes.contains(statusCode)) {
        return (
          success: false,
          shouldDrop: true,
          statusCode: statusCode,
          dropReason: '4xx_error',
          errorMessage: 'HTTP $statusCode',
          retryAfter: null,
          deferred: false,
          responseBodyPreview: responseBodyPreview?.text,
        );
      }

      return (
        success: false,
        shouldDrop: false,
        statusCode: statusCode,
        dropReason: null,
        errorMessage: 'HTTP $statusCode',
        retryAfter: _retryableClientErrorStatusCodes.contains(statusCode)
            ? _parseRetryAfter(response.headers.value('retry-after'))
            : null,
        deferred: false,
        responseBodyPreview: null,
      );
    } catch (e) {
      // 画面操作が無い状況でも上流断を検知できるよう、再送の失敗も判定に含める。
      // 接続確立の失敗が最も多いため、応答受信より前の例外もここで受け取る。
      if (_shouldCountUpstreamFailure(e)) {
        _recordUpstreamFailure();
      }

      return (
        success: false,
        shouldDrop: false,
        statusCode: 0,
        dropReason: null,
        errorMessage: e.toString(),
        retryAfter: null,
        deferred: false,
        responseBodyPreview: null,
      );
    } finally {
      // 共有クライアントをここで閉じない
    }
  }

  /// 上流からの応答本文を締め切り付きで読み取ります。
  ///
  /// 締め切りを過ぎた場合は購読を打ち切って接続を破棄します。読み取りを
  /// 放置すると、応答が遅い上流に対して `HttpClient` の接続枠を占有し続け、
  /// 後続のリクエストが空き待ちで滞留します。
  ///
  /// [response] 読み取る上流応答。
  /// [deadline] リクエスト全体の締め切り。
  ///
  /// Returns: 受信した本文。
  ///
  /// Throws:
  ///   * [TimeoutException] 締め切りまでに読み切れなかった場合。
  Future<Uint8List> _readResponseBytes(
    HttpClientResponse response,
    DateTime deadline,
  ) async {
    final builder = BytesBuilder(copy: false);
    await _consumeResponseBody(response, deadline, onData: builder.add);
    return builder.takeBytes();
  }

  /// 断られた応答の本文の先頭を読み取ります。
  ///
  /// [ProxyConfig.quarantineResponseBodyMaxBytes] が 0 より大きく、
  /// `Content-Type` が `text/*`、`application/json` または `+json` で終わる
  /// 種類で、文字コードが UTF-8（指定なしを含む）の場合だけ読み取ります。
  /// gzip で圧縮された本文は、[_maxCompressedPreviewSourceBytes] までなら
  /// 解凍してから先頭を取ります。その他の圧縮方式は読み取りません。
  /// 先頭は UTF-8 の文字の途中で切りません。
  ///
  /// 読み取る場合は本文を最後まで受信し、接続を解放します。読み取らない
  /// 場合は何も受信しないため、呼び出し側で [_drainResponse] を呼びます。
  ///
  /// [response] 上流の応答。
  /// [deadline] リクエスト全体の締め切り。
  ///
  /// Returns: 本文の先頭を持つ値。読み取らない場合は `null`。受信や解凍に
  ///   失敗した場合は、先頭が `null` の値（本文は受信を終えているため、
  ///   改めて読み捨てる必要はありません）。
  Future<({String? text})?> _readResponseBodyPreview(
    HttpClientResponse response,
    DateTime deadline,
  ) async {
    final maxBytes = _config?.quarantineResponseBodyMaxBytes ?? 0;
    if (maxBytes <= 0) {
      return null;
    }

    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name] = values.join(', ');
    });
    if (!_isPreviewableContentType(
        _getHeaderValueIgnoreCase(headers, 'content-type'))) {
      return null;
    }
    final encoding = _getHeaderValueIgnoreCase(headers, 'content-encoding')
        ?.trim()
        .toLowerCase();
    final isGzip = _isGzipOnlyContentEncoding(headers);
    if (!isGzip &&
        encoding != null &&
        encoding.isNotEmpty &&
        encoding != 'identity') {
      return null;
    }

    // gzip は全体を読み取ってから解凍し、そうでなければ先頭だけを残す
    final limit = isGzip ? _maxCompressedPreviewSourceBytes : maxBytes + 4;
    final builder = BytesBuilder(copy: false);
    var exceeded = false;
    try {
      await _consumeResponseBody(response, deadline, onData: (chunk) {
        final room = limit - builder.length;
        if (room <= 0) {
          exceeded = true;
          return;
        }
        if (chunk.length > room) {
          exceeded = true;
          builder.add(chunk.sublist(0, room));
        } else {
          builder.add(chunk);
        }
      });
    } catch (_) {
      return (text: null);
    }

    var bytes = builder.takeBytes();
    if (isGzip) {
      final decoded = exceeded ? null : _tryDecodeGzip(bytes);
      if (decoded == null) {
        return (text: null);
      }
      bytes = decoded;
    }
    return (text: _truncateUtf8(bytes, maxBytes));
  }

  /// 本文の先頭を残す対象の `Content-Type` かどうかを返します。
  ///
  /// [contentType] `Content-Type` ヘッダの値。
  ///
  /// Returns: `text/*`、`application/json`、`+json` で終わる種類で、
  ///   文字コードが UTF-8 か US-ASCII（指定なしを含む）の場合は `true`。
  bool _isPreviewableContentType(String? contentType) {
    if (contentType == null) {
      return false;
    }
    final ContentType parsed;
    try {
      parsed = ContentType.parse(contentType);
    } catch (_) {
      return false;
    }
    final primary = parsed.primaryType.toLowerCase();
    final sub = parsed.subType.toLowerCase();
    final isTextual = primary == 'text' ||
        (primary == 'application' && (sub == 'json' || sub.endsWith('+json')));
    if (!isTextual) {
      return false;
    }
    final charset = parsed.charset?.toLowerCase();
    return charset == null ||
        charset == 'utf-8' ||
        charset == 'utf8' ||
        charset == 'us-ascii';
  }

  /// バイト列を、UTF-8 の文字の途中で切らずに上限までの文字列にします。
  ///
  /// [bytes] UTF-8 のバイト列。
  /// [maxBytes] 上限のバイト数。
  ///
  /// Returns: 上限以内の文字列。壊れたバイトは U+FFFD になります。
  String _truncateUtf8(List<int> bytes, int maxBytes) {
    var end = bytes.length;
    if (end > maxBytes) {
      end = maxBytes;
      // 続きのバイト（10xxxxxx）の前で切らないよう、文字の先頭まで戻す
      while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
        end--;
      }
    }
    return utf8.decode(bytes.sublist(0, end), allowMalformed: true);
  }

  /// 上流からの応答本文を読み捨てて接続を解放します。
  ///
  /// 本文を読み切らないと `HttpClient` の接続が解放されず、キューの再送が
  /// `maxConnectionsPerHost` に達した時点で空き待ちのまま停止します。
  /// 応答を返した事実だけを使うため、読み切れない場合も例外にしません。
  ///
  /// [response] 読み捨てる上流応答。
  /// [deadline] リクエスト全体の締め切り。
  Future<void> _drainResponse(
    HttpClientResponse response,
    DateTime deadline,
  ) async {
    try {
      await _consumeResponseBody(response, deadline);
    } catch (_) {
      // 読み切れなくても、受信済みのステータスによる判定は続行する
    }
  }

  /// 上流からの応答本文を締め切り付きで受信します。
  ///
  /// [onData] を省略した場合は読み捨てます。締め切りを過ぎた場合や受信に
  /// 失敗した場合は購読を打ち切り、接続を破棄します。
  ///
  /// [response] 受信する上流応答。
  /// [deadline] リクエスト全体の締め切り。
  /// [onData] 受信したチャンクの受け取り先。
  ///
  /// Throws:
  ///   * [TimeoutException] 締め切りまでに受信し切れなかった場合。
  Future<void> _consumeResponseBody(
    HttpClientResponse response,
    DateTime deadline, {
    void Function(List<int> chunk)? onData,
  }) async {
    final subscription = response.listen(onData, cancelOnError: true);
    try {
      await subscription.asFuture<void>().timeout(_remainingUntil(deadline));
    } catch (_) {
      // 受信を打ち切る場合も接続を残さない
      await subscription.cancel();
      rethrow;
    }
  }

  /// 上流へ圧縮を求めるかどうかです。
  bool get _isUpstreamCompressionEnabled =>
      _config?.enableUpstreamCompression ?? true;

  /// 上流へ送る `Accept-Encoding` の値を返します。
  ///
  /// 転送・キュー再送・ウォームアップ・別 origin の中継で同じ値を送り、
  /// `Vary: Accept-Encoding` の応答を保存しても、経路によって応答が
  /// 割れないようにします。
  String get _upstreamAcceptEncoding =>
      _isUpstreamCompressionEnabled ? _compressedAcceptEncoding : 'identity';

  /// `Content-Encoding` が gzip だけを指しているかどうかを返します。
  ///
  /// [headers] 上流の応答ヘッダ。
  ///
  /// Returns: `identity` を除いた方式が `gzip`（`x-gzip`）1 つだけの場合は
  ///   `true`。
  bool _isGzipOnlyContentEncoding(Map<String, String> headers) {
    final value = _getHeaderValueIgnoreCase(headers, 'content-encoding');
    if (value == null) {
      return false;
    }

    final codings = value
        .split(',')
        .map((coding) => coding.trim().toLowerCase())
        .where((coding) => coding.isNotEmpty && coding != 'identity')
        .toList(growable: false);
    return codings.length == 1 &&
        (codings.single == 'gzip' || codings.single == 'x-gzip');
  }

  /// 上流が gzip で圧縮した応答本文を解凍します。
  ///
  /// 解凍した場合は `Content-Encoding` と `Content-Length` を外します。長さは
  /// shelf が解凍後の本文から決めます。本文を持たない応答（`HEAD`・`204`・
  /// `304`・空の本文）は、解凍せずにヘッダだけを外します。同じ URL の `GET`
  /// の応答と見え方を揃えるためです。
  ///
  /// 圧縮を求めていない場合、`Content-Encoding` が gzip だけを指していない
  /// 場合（br など proxy が求めない方式）、解凍に失敗した場合は、ヘッダも
  /// 本文も変えずに返します。解凍に失敗した本文は [_shouldPersistResponse] が
  /// 保存しません。状態コードを変えないのは、更新系の応答を 5xx と誤って
  /// キューへ入れないためです。
  ///
  /// [method] 要求のメソッド。
  /// [statusCode] 上流の状態コード。
  /// [headers] サニタイズ済みの上流の応答ヘッダ。
  /// [body] 受け取った本文。
  ///
  /// Returns: WebView へ返し、キャッシュへ保存するヘッダと本文。
  ({Map<String, String> headers, Uint8List body}) _decodeUpstreamBody({
    required String method,
    required int statusCode,
    required Map<String, String> headers,
    required Uint8List body,
  }) {
    if (!_isUpstreamCompressionEnabled ||
        !_isGzipOnlyContentEncoding(headers)) {
      return (headers: headers, body: body);
    }

    // 範囲の応答は圧縮後のバイト列の一部で、単独では解凍できない
    if (statusCode == HttpStatus.partialContent ||
        _getHeaderValueIgnoreCase(headers, 'content-range') != null) {
      return (headers: headers, body: body);
    }

    final decodedHeaders = Map<String, String>.from(headers)
      ..removeWhere((key, _) {
        final lowerKey = key.toLowerCase();
        return lowerKey == 'content-encoding' || lowerKey == 'content-length';
      });

    if (method.toUpperCase() == 'HEAD' ||
        statusCode == HttpStatus.noContent ||
        statusCode == HttpStatus.notModified ||
        body.isEmpty) {
      return (headers: decodedHeaders, body: body);
    }

    final decoded = _tryDecodeGzip(body);
    if (decoded == null) {
      return (headers: headers, body: body);
    }
    return (headers: decodedHeaders, body: decoded);
  }

  /// gzip の本文を、大きさの上限と末尾の検証付きで解凍します。
  ///
  /// dart:io の解凍器は、途中で切れた gzip を例外なく途中まで解凍して返すため、
  /// 末尾の ISIZE（解凍後の長さの下位 32 ビット）と解凍した長さを照らし合わせ、
  /// 切れた本文を見分けます。ISIZE は最後のメンバーの長さのため、複数の
  /// メンバーを連ねた gzip は一致せず、解凍しない扱いになります。
  ///
  /// 解凍は呼び出した isolate で同期的に行います。
  ///
  /// [body] gzip の本文。
  ///
  /// Returns: 解凍した本文。壊れている、途中で切れている、解凍後の大きさが
  ///   [_maxDecompressedBodyBytes] を超える場合は `null`。
  Uint8List? _tryDecodeGzip(Uint8List body) {
    // ヘッダ 10 バイトと末尾 8 バイトに満たないものは gzip ではない
    if (body.length < 18) {
      return null;
    }

    final output = _LimitedBytesSink(_maxDecompressedBodyBytes);
    try {
      final input = gzip.decoder.startChunkedConversion(output);
      for (var offset = 0;
          offset < body.length;
          offset += _gzipDecodeChunkBytes) {
        final end = offset + _gzipDecodeChunkBytes < body.length
            ? offset + _gzipDecodeChunkBytes
            : body.length;
        input.add(Uint8List.sublistView(body, offset, end));
      }
      input.close();
    } catch (_) {
      return null;
    }

    final decoded = output.takeBytes();
    final trailer = ByteData.sublistView(body, body.length - 4);
    final expectedSize = trailer.getUint32(0, Endian.little);
    if (decoded.length & 0xffffffff != expectedSize) {
      return null;
    }
    return decoded;
  }

  /// 内部で再利用するHttpClientインスタンスを返却します。
  ///
  /// 共有HttpClientをインスタンスで保持し、個々のリクエストで
  /// 再生成しないようにします。アプリケーション終了時に `stop()` で
  /// `close()` します。
  ///
  /// 自動解凍は生成時に無効へ固定します。共有インスタンスのため、
  /// 利用箇所ごとに書き換えると同時実行時に互いの設定を上書きします。
  /// また解凍だけを行うと `Content-Encoding` が残ったまま本文が
  /// 非圧縮になり、そのまま保存すると復元できない組になります。
  HttpClient _getOrCreateHttpClient() {
    if (_httpClient != null) return _httpClient!;

    _httpClient = HttpClient()
      ..connectionTimeout = _config?.connectTimeout ?? _defaultConnectTimeout
      ..autoUncompress = false
      ..maxConnectionsPerHost = 50;

    return _httpClient!;
  }

  /// 期限切れキャッシュをパージします。
  /// エラーが発生しても例外をスローしません。
  Future<void> _purgeExpiredCache() async {
    try {
      await clearExpiredCache();
      await _cacheWriteLock.synchronized(_evictCacheOverLimit);
    } catch (e) {
      // エラーをログ出力するが例外はスローしない
    }
  }

  /// オフライン時のフォールバックHTMLコンテンツを取得します。
  ///
  /// GETリクエストでキャッシュが見つからない場合に
  /// 表示するユーザーフレンドリーなメッセージを返却します。
  /// 差し替え HTML は、目印だけを監視スクリプトへ置き換えます。
  ///
  /// Returns: オフライン用HTMLコンテンツ。
  String _getOfflineFallbackContent() {
    final options =
        _buildOfflineRecoveryOptions(OfflineRecoveryPageKind.offlineFallback);
    final customContent = _config?.offlineFallbackHtml;
    if (customContent != null && customContent.isNotEmpty) {
      return applyOfflineRecoveryPlaceholder(customContent, options);
    }

    return buildDefaultOfflineRecoveryPage(options);
  }

  /// 代替ページと 504 ページへ埋め込む監視スクリプトの設定を組み立てます。
  ///
  /// [pageKind] 埋め込み先のページの種類。
  ///
  /// Returns: 現在の設定に基づく監視スクリプトの設定。
  OfflineRecoveryScriptOptions _buildOfflineRecoveryOptions(
    OfflineRecoveryPageKind pageKind,
  ) {
    final config = _config;
    return OfflineRecoveryScriptOptions(
      pageKind: pageKind,
      statusPath: _statusPath,
      pollInterval:
          config?.autoReloadPollInterval ?? _defaultAutoReloadPollInterval,
      queueWaitTimeout: config?.autoReloadQueueWaitTimeout ??
          _defaultAutoReloadQueueWaitTimeout,
      requestTimeout: config?.requestTimeout ?? _defaultRequestTimeout,
      offlinePageAutoReload: config?.enableOfflinePageAutoReload ?? true,
      continuation: config?.enableAutoReloadContinuation ?? true,
      gatewayTimeoutAutoReload: config?.enableGatewayTimeoutAutoReload ?? false,
    );
  }

  /// プロキシイベントを発生させます。
  ///
  /// イベントストリームにイベントを送信し、リアルタイム監視や
  /// ログ出力に使用されます。ストリームが閉じている場合は無視します。
  ///
  /// [ProxyConfig.includeQueryInEvents] が `false` の間は、[url] のクエリと
  /// フラグメントを取り除いて載せます。[data] 内の URL 項目は呼び出し側で
  /// [_eventUrl] / [_eventUrlOrNull] を通します。
  ///
  /// [type] イベントタイプ。
  /// [url] 関連するURL。
  /// [data] 追加情報。
  void _emitEvent(ProxyEventType type, String url, Map<String, dynamic> data) {
    if (!_eventController.isClosed) {
      _eventController.add(ProxyEvent(
        type: type,
        url: _eventUrl(url),
        timestamp: DateTime.now(),
        data: data,
      ));
    }
  }

  /// イベントに載せる形へ URL を整えます。
  ///
  /// クエリには検索語や一度きりの符号、セッション識別子が入ることが多く、
  /// イベントはログ収集へ送られやすいため、
  /// [ProxyConfig.includeQueryInEvents] が `true` の場合を除き、クエリ
  /// （`?` 以降）とフラグメント（`#` 以降）を取り除きます。
  ///
  /// [url] イベントに載せる URL。絶対 URL でも相対 URL でも構いません。
  ///
  /// Returns: 設定に応じてクエリとフラグメントを取り除いた URL。
  String _eventUrl(String url) {
    if (_config?.includeQueryInEvents ?? false) {
      return url;
    }
    return _stripQueryAndFragment(url);
  }

  /// [_eventUrl] の `null` を受け付ける版です。
  ///
  /// [url] イベントに載せる URL。
  ///
  /// Returns: [url] が `null` なら `null`、それ以外は [_eventUrl] の結果。
  String? _eventUrlOrNull(String? url) {
    return url == null ? null : _eventUrl(url);
  }

  /// URL からクエリとフラグメントを取り除きます。
  ///
  /// 解析できない値でも取り除けるよう、文字列の最初の `?` または `#` から
  /// 後ろを落とします。
  ///
  /// [url] 対象の URL。
  ///
  /// Returns: クエリとフラグメントを除いた URL。
  static String _stripQueryAndFragment(String url) {
    final cut = url.indexOf(RegExp(r'[?#]'));
    return cut == -1 ? url : url.substring(0, cut);
  }

  // ──────────────────────────────────────────────────────
  // データマッピング用ヘルパーメソッド
  // ──────────────────────────────────────────────────────

  /// HiveのマップデータをCacheEntryオブジェクトに変換します。
  ///
  /// [data] Hiveから読み込んだキャッシュデータ。
  ///
  /// Returns: 変換されたCacheEntryオブジェクト。
  CacheEntry _mapToCacheEntry(Map data) {
    return CacheEntry(
      url: data['url'] as String? ?? '',
      statusCode: data['statusCode'] as int? ?? 0,
      contentType: data['contentType'] as String? ?? '',
      createdAt: DateTime.parse(
          data['createdAt'] as String? ?? DateTime.now().toIso8601String()),
      expiresAt: DateTime.parse(
          data['expiresAt'] as String? ?? DateTime.now().toIso8601String()),
      status: _determineStatus(data),
      sizeBytes: data['sizeBytes'] as int? ?? 0,
    );
  }

  /// キャッシュデータからキャッシュ状態を判定します。
  ///
  /// TTL、Stale期限と現在時刻を比較して、
  /// キャッシュの状態を判定します。
  ///
  /// [data] キャッシュデータ。
  ///
  /// Returns: キャッシュ状態。
  CacheStatus _determineStatus(Map data) {
    final now = DateTime.now();
    final expiresAt = DateTime.parse(data['expiresAt'] as String);
    final contentType =
        data['contentType'] as String? ?? 'application/octet-stream';

    if (now.isBefore(expiresAt)) {
      return CacheStatus.fresh;
    }

    final staleUntil = _calculateStaleExpiration(expiresAt, contentType);
    if (now.isBefore(staleUntil)) {
      return CacheStatus.stale;
    }

    return CacheStatus.expired;
  }

  /// HiveのマップデータをCookieInfoオブジェクトに変換します。
  ///
  /// セキュリティのためCookie値は常にマスクされます。
  ///
  /// [data] Hiveから読み込んだCookieデータ。
  ///
  /// Returns: 変換されたCookieInfoオブジェクト。
  CookieInfo _mapToCookieInfo(Map data) {
    return CookieInfo(
      name: data['name'] as String? ?? '',
      value: '***', // セキュリティのため常に値をマスク
      domain: data['domain'] as String? ?? '',
      path: data['path'] as String? ?? '/',
      expires: data['expires'] != null
          ? DateTime.parse(data['expires'] as String)
          : null,
      secure: data['secure'] as bool? ?? false,
      sameSite: data['sameSite'] as String?,
    );
  }

  /// HiveのマップデータをQueuedRequestオブジェクトに変換します。
  ///
  /// キューに保存されたリクエスト情報をオブジェクトに再構築します。
  /// 機密情報を含み得るヘッダの値はマスクします。
  ///
  /// [data] Hiveから読み込んだキューデータ。
  /// [pendingMigration] 移行を待っている旧平文キューの項目かどうか。
  ///
  /// Returns: 変換されたQueuedRequestオブジェクト。
  QueuedRequest _mapToQueuedRequest(Map data, {bool pendingMigration = false}) {
    return QueuedRequest(
      url: data['url'] as String? ?? '',
      method: data['method'] as String? ?? 'GET',
      headers: _maskSensitiveHeaders(
        Map<String, String>.from(data['headers'] as Map? ?? {}),
      ),
      pendingMigration: pendingMigration,
      queuedAt: DateTime.parse(
          data['queuedAt'] as String? ?? DateTime.now().toIso8601String()),
      acceptedAt: DateTime.tryParse(_resolveQueuedAcceptedAt(data) ?? '') ??
          DateTime.now(),
      retryCount: data['retryCount'] as int? ?? 0,
      nextRetryAt: DateTime.parse(
          data['nextRetryAt'] as String? ?? DateTime.now().toIso8601String()),
      idempotencyKey: data['idempotencyKey'] as String?,
    );
  }

  /// Hive のマップデータを DroppedRequest オブジェクトに変換します。
  ///
  /// [data] Hive から読み込んだドロップ履歴データです。
  /// [pendingMigration] 移行を待っている旧平文履歴の項目かどうかです。
  /// 戻り値は変換された [DroppedRequest] オブジェクトです。
  DroppedRequest _mapToDroppedRequest(
    Map data, {
    bool pendingMigration = false,
  }) {
    return DroppedRequest(
      pendingMigration: pendingMigration,
      url: data['url'] as String? ?? '',
      method: data['method'] as String? ?? 'GET',
      droppedAt: DateTime.parse(
        data['droppedAt'] as String? ?? DateTime.now().toIso8601String(),
      ),
      dropReason: data['dropReason'] as String? ?? 'dropped',
      statusCode: data['statusCode'] as int? ?? 0,
      errorMessage: data['errorMessage'] as String? ?? '',
      // 旧バージョンの履歴には項目が無いため、未確認として扱う
      acknowledged: data['acknowledged'] as bool? ?? false,
      // 0.19.0 より前の履歴には項目が無い
      idempotencyKey: data['idempotencyKey'] as String?,
      acceptedAt: DateTime.tryParse(data['acceptedAt'] as String? ?? ''),
    );
  }

  /// 遷移先 URL を proxy / upstream / 外部のいずれかへ解決します。
  ProxyNavigationResolution _resolveNavigationTargetInternal({
    required String targetUrl,
    String? sourceUrl,
  }) {
    final trimmedTargetUrl = targetUrl.trim();
    if (trimmedTargetUrl.isEmpty) {
      return _buildNavigationResolution(
        inputUrl: targetUrl,
        disposition: ProxyNavigationDisposition.invalid,
        reason: ProxyNavigationReason.invalidUrl,
      );
    }

    final parsedTargetUri = Uri.tryParse(trimmedTargetUrl);
    if (parsedTargetUri == null) {
      return _buildNavigationResolution(
        inputUrl: targetUrl,
        disposition: ProxyNavigationDisposition.invalid,
        reason: ProxyNavigationReason.invalidUrl,
      );
    }

    final needsSourceUrl = !parsedTargetUri.hasScheme;
    Uri? resolvedSourceUri;
    var usedSourceUrl = false;
    Uri normalizedTargetUri;

    if (needsSourceUrl) {
      final trimmedSourceUrl = sourceUrl?.trim();
      if (trimmedSourceUrl == null || trimmedSourceUrl.isEmpty) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          disposition: ProxyNavigationDisposition.unresolved,
          reason: ProxyNavigationReason.relativeUrlWithoutSource,
        );
      }

      resolvedSourceUri = _tryParseAbsoluteHttpUrl(trimmedSourceUrl);
      if (resolvedSourceUri == null) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          disposition: ProxyNavigationDisposition.unresolved,
          reason: ProxyNavigationReason.invalidSourceUrl,
        );
      }

      normalizedTargetUri = resolvedSourceUri.resolveUri(parsedTargetUri);
      usedSourceUrl = true;
    } else {
      normalizedTargetUri = parsedTargetUri;
    }

    final scheme = normalizedTargetUri.scheme.toLowerCase();
    if (!_isHttpScheme(scheme)) {
      return _buildNavigationResolution(
        inputUrl: targetUrl,
        sourceUri: resolvedSourceUri,
        normalizedTargetUri: normalizedTargetUri,
        disposition: ProxyNavigationDisposition.external,
        reason: ProxyNavigationReason.nonHttpScheme,
        usedSourceUrl: usedSourceUrl,
      );
    }

    final targetIsProxyUrl = _isProxyEndpointUri(normalizedTargetUri);
    final usedLoopbackAlias = targetIsProxyUrl &&
        _config != null &&
        normalizedTargetUri.host.toLowerCase() != _config!.host.toLowerCase() &&
        _isLoopbackHost(normalizedTargetUri.host) &&
        _isLoopbackHost(_config!.host);

    if (targetIsProxyUrl) {
      final isStaticResource =
          _isIndexedStaticResourcePath(normalizedTargetUri.path);
      if (isStaticResource) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          sourceUri: resolvedSourceUri,
          normalizedTargetUri: normalizedTargetUri,
          proxyUri: normalizedTargetUri,
          disposition: ProxyNavigationDisposition.localOnly,
          reason: ProxyNavigationReason.staticResource,
          usedSourceUrl: usedSourceUrl,
          usedLoopbackAlias: usedLoopbackAlias,
          isStaticResource: true,
        );
      }

      final upstreamUri = _tryBuildUpstreamUriFromPathAndQuery(
        path: normalizedTargetUri.path,
        query: normalizedTargetUri.query,
        fragment: normalizedTargetUri.fragment,
      );
      if (upstreamUri == null) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          sourceUri: resolvedSourceUri,
          normalizedTargetUri: normalizedTargetUri,
          proxyUri: normalizedTargetUri,
          disposition: ProxyNavigationDisposition.unresolved,
          // ミラー中継のパスは origin の設定有無ではなく許可の有無で決まる
          reason: _isMirroredOriginPath(normalizedTargetUri.path)
              ? ProxyNavigationReason.outsideProxyScope
              : ProxyNavigationReason.missingConfiguredOrigin,
          usedSourceUrl: usedSourceUrl,
          usedLoopbackAlias: usedLoopbackAlias,
        );
      }

      return _buildNavigationResolution(
        inputUrl: targetUrl,
        sourceUri: resolvedSourceUri,
        normalizedTargetUri: normalizedTargetUri,
        upstreamUri: upstreamUri,
        proxyUri: normalizedTargetUri,
        disposition: ProxyNavigationDisposition.inWebView,
        reason: ProxyNavigationReason.proxyUrl,
        usedSourceUrl: usedSourceUrl,
        usedLoopbackAlias: usedLoopbackAlias,
      );
    }

    if (_isSameOriginAsConfiguredOrigin(normalizedTargetUri)) {
      final proxyUri = _buildProxyUriFromUpstreamUri(normalizedTargetUri);
      if (proxyUri == null) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          sourceUri: resolvedSourceUri,
          normalizedTargetUri: normalizedTargetUri,
          upstreamUri: normalizedTargetUri,
          disposition: ProxyNavigationDisposition.unresolved,
          reason: ProxyNavigationReason.outsideProxyScope,
          usedSourceUrl: usedSourceUrl,
        );
      }

      return _buildNavigationResolution(
        inputUrl: targetUrl,
        sourceUri: resolvedSourceUri,
        normalizedTargetUri: normalizedTargetUri,
        upstreamUri: normalizedTargetUri,
        proxyUri: proxyUri,
        disposition: ProxyNavigationDisposition.inWebView,
        reason: ProxyNavigationReason.configuredOriginUrl,
        usedSourceUrl: usedSourceUrl,
      );
    }

    if (_isMirroredOrigin(normalizedTargetUri)) {
      final proxyUri = _buildMirroredProxyUri(normalizedTargetUri);
      if (proxyUri == null) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          sourceUri: resolvedSourceUri,
          normalizedTargetUri: normalizedTargetUri,
          upstreamUri: normalizedTargetUri,
          disposition: ProxyNavigationDisposition.unresolved,
          reason: ProxyNavigationReason.outsideProxyScope,
          usedSourceUrl: usedSourceUrl,
        );
      }

      return _buildNavigationResolution(
        inputUrl: targetUrl,
        sourceUri: resolvedSourceUri,
        normalizedTargetUri: normalizedTargetUri,
        upstreamUri: normalizedTargetUri,
        proxyUri: proxyUri,
        disposition: ProxyNavigationDisposition.inWebView,
        reason: ProxyNavigationReason.mirroredOriginUrl,
        usedSourceUrl: usedSourceUrl,
      );
    }

    if (_isLoopbackHttpUri(normalizedTargetUri)) {
      // ポートのみが現行ポートと異なる旧 proxy URL は現行ポートへ読み替える
      final rewrittenProxyUri =
          resolveReloadUri(normalizedTargetUri.toString());
      if (rewrittenProxyUri != null) {
        return _buildNavigationResolution(
          inputUrl: targetUrl,
          sourceUri: resolvedSourceUri,
          normalizedTargetUri: normalizedTargetUri,
          upstreamUri: _tryBuildUpstreamUriFromPathAndQuery(
            path: rewrittenProxyUri.path,
            query: rewrittenProxyUri.query,
            fragment: rewrittenProxyUri.fragment,
          ),
          proxyUri: rewrittenProxyUri,
          disposition: ProxyNavigationDisposition.inWebView,
          reason: ProxyNavigationReason.stalePortUrl,
          usedSourceUrl: usedSourceUrl,
          usedLoopbackAlias: normalizedTargetUri.host.toLowerCase() !=
              _effectiveHost.toLowerCase(),
        );
      }

      return _buildNavigationResolution(
        inputUrl: targetUrl,
        sourceUri: resolvedSourceUri,
        normalizedTargetUri: normalizedTargetUri,
        disposition: ProxyNavigationDisposition.unresolved,
        reason: ProxyNavigationReason.unknownLoopbackUrl,
        usedSourceUrl: usedSourceUrl,
      );
    }

    return _buildNavigationResolution(
      inputUrl: targetUrl,
      sourceUri: resolvedSourceUri,
      normalizedTargetUri: normalizedTargetUri,
      disposition: ProxyNavigationDisposition.external,
      reason: ProxyNavigationReason.externalOrigin,
      usedSourceUrl: usedSourceUrl,
    );
  }

  /// WebView delegate 向けの推奨アクションを構築します。
  ProxyWebViewNavigationRecommendation _recommendWebViewNavigation({
    required String targetUrl,
    String? sourceUrl,
    required bool allowInPlace,
  }) {
    final resolution = _resolveNavigationTargetInternal(
      targetUrl: targetUrl,
      sourceUrl: sourceUrl,
    );

    switch (resolution.disposition) {
      case ProxyNavigationDisposition.external:
        final externalUri = resolution.normalizedTargetUri;
        if (externalUri == null) {
          return ProxyWebViewNavigationRecommendation.cancel(
            resolution: resolution,
          );
        }
        return ProxyWebViewNavigationRecommendation.launchExternal(
          resolution: resolution,
          externalUri: externalUri,
        );
      case ProxyNavigationDisposition.unresolved:
      case ProxyNavigationDisposition.invalid:
        return ProxyWebViewNavigationRecommendation.cancel(
          resolution: resolution,
        );
      case ProxyNavigationDisposition.inWebView:
      case ProxyNavigationDisposition.localOnly:
        final proxyUri = resolution.proxyUri;
        if (proxyUri == null) {
          return ProxyWebViewNavigationRecommendation.cancel(
            resolution: resolution,
          );
        }

        if (allowInPlace && _canAllowWebViewNavigationInPlace(resolution)) {
          return ProxyWebViewNavigationRecommendation.allow(
            resolution: resolution,
          );
        }

        return ProxyWebViewNavigationRecommendation.loadProxyUrl(
          resolution: resolution,
          webViewUri: proxyUri,
        );
    }
  }

  /// WebView が現在の navigation をそのまま継続できるかどうかを返します。
  bool _canAllowWebViewNavigationInPlace(
    ProxyNavigationResolution resolution,
  ) {
    final normalizedTargetUri = resolution.normalizedTargetUri;
    final proxyUri = resolution.proxyUri;
    if (normalizedTargetUri == null || proxyUri == null) {
      return false;
    }

    return normalizedTargetUri == proxyUri;
  }

  /// 解決結果オブジェクトを構築します。
  ProxyNavigationResolution _buildNavigationResolution({
    required String inputUrl,
    required ProxyNavigationDisposition disposition,
    required ProxyNavigationReason reason,
    Uri? sourceUri,
    Uri? normalizedTargetUri,
    Uri? upstreamUri,
    Uri? proxyUri,
    bool usedSourceUrl = false,
    bool usedLoopbackAlias = false,
    bool isStaticResource = false,
  }) {
    return ProxyNavigationResolution(
      inputUrl: inputUrl,
      sourceUri: sourceUri,
      normalizedTargetUri: normalizedTargetUri,
      upstreamUri: upstreamUri,
      proxyUri: proxyUri,
      disposition: disposition,
      reason: reason,
      usedSourceUrl: usedSourceUrl,
      usedLoopbackAlias: usedLoopbackAlias,
      isStaticResource: isStaticResource,
    );
  }

  /// 現在稼働中の proxy ポートを返します。
  int? get _activeProxyPort => _boundPort;

  /// HTTP または HTTPS スキームかどうかを返します。
  bool _isHttpScheme(String scheme) {
    return scheme == 'http' || scheme == 'https';
  }

  /// redirect として明示処理する HTTP ステータスかどうかを返します。
  bool _isRedirectStatusCode(int statusCode) {
    return _redirectStatusCodes.contains(statusCode);
  }

  /// URL 文字列を絶対 HTTP(S) URI として解釈します。
  Uri? _tryParseAbsoluteHttpUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) {
      return null;
    }
    if (!_isHttpScheme(uri.scheme.toLowerCase()) || uri.host.isEmpty) {
      return null;
    }
    return uri;
  }

  /// proxy の loopback エンドポイント URL かどうかを返します。
  bool _isProxyEndpointUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'http' || uri.host.isEmpty) {
      return false;
    }

    final proxyPort = _activeProxyPort;
    if (proxyPort == null || _effectivePort(uri) != proxyPort) {
      return false;
    }

    final configuredHost = _config?.host ?? '';
    if (configuredHost.isNotEmpty &&
        uri.host.toLowerCase() == configuredHost.toLowerCase()) {
      return true;
    }

    return configuredHost.isNotEmpty &&
        _isLoopbackHost(uri.host) &&
        _isLoopbackHost(configuredHost);
  }

  /// loopback ホスト名かどうかを返します。
  bool _isLoopbackHost(String host) {
    return _loopbackHosts.contains(host.toLowerCase());
  }

  /// loopback の HTTP(S) URL かどうかを返します。
  bool _isLoopbackHttpUri(Uri uri) {
    return uri.scheme.toLowerCase() == 'http' && _isLoopbackHost(uri.host);
  }

  /// 起動時に AssetManifest を走査して静的リソース一覧を構築します。
  Future<void> _initializeStaticResourceIndex() async {
    _staticResourceAssetMap.clear();
    _staticResourceEntityTags.clear();

    try {
      for (final key in await _loadStaticResourceAssetKeys()) {
        final publicPath = _toStaticResourcePublicPath(key);
        if (publicPath == null) {
          continue;
        }

        _staticResourceAssetMap.putIfAbsent(publicPath, () => key);
      }
    } catch (_) {
      // 静的資産を使わないアプリでも起動できるよう、失敗時は空一覧で継続する。
    }
  }

  /// AssetManifest から asset key 一覧を読み込みます。
  Future<Iterable<String>> _loadStaticResourceAssetKeys() async {
    try {
      final assetManifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      return assetManifest.listAssets();
    } catch (_) {
      final assetManifestJson =
          await rootBundle.loadString('AssetManifest.json');
      final decoded = jsonDecode(assetManifestJson);
      if (decoded is! Map) {
        return const <String>[];
      }
      return decoded.keys.whereType<String>();
    }
  }

  /// 起動時に構築した静的リソース一覧に存在する path かどうかを返します。
  bool _isIndexedStaticResourcePath(String path) {
    return _staticResourceAssetMap
        .containsKey(_normalizeStaticResourceRequestPath(path));
  }

  /// リクエスト path を静的リソース一覧照合用に正規化します。
  String _normalizeStaticResourceRequestPath(String path) {
    final normalizedPath = path.startsWith('/') ? path.substring(1) : path;
    return normalizedPath.replaceAll('\\', '/');
  }

  /// asset key を proxy 公開 URL の path へ変換します。
  String? _toStaticResourcePublicPath(String assetKey) {
    for (final prefix in _staticResourceAssetPrefixes) {
      if (!assetKey.startsWith(prefix)) {
        continue;
      }

      final suffix = assetKey.substring(prefix.length).replaceAll('\\', '/');
      if (suffix.isEmpty) {
        return null;
      }

      return suffix.startsWith('/') ? suffix.substring(1) : suffix;
    }

    return null;
  }

  /// path と query から upstream URI を構築します。
  Uri _buildUpstreamUriFromParts({
    required String path,
    String query = '',
    String fragment = '',
  }) {
    final upstreamUri = _tryBuildUpstreamUriFromPathAndQuery(
      path: path,
      query: query,
      fragment: fragment,
    );
    if (upstreamUri == null) {
      // 中継のパスは origin の設定ではなく許可の有無で決まるため、
      // ウォームアップの失敗理由として区別できるようにする。
      throw StateError(
        _isMirroredOriginPath(path)
            ? 'Mirrored origin is not allowed: $path'
            : 'No upstream origin configured',
      );
    }
    return upstreamUri;
  }

  /// path と query から upstream URI を構築します。
  ///
  /// ミラー中継のパスは設定した別 origin へ、それ以外は設定済み origin へ
  /// 解決します。転送、キャッシュキー、ウォームアップ、遷移解決が同じ
  /// 対応関係を使えるよう、パスから upstream への変換はここに集約します。
  ///
  /// [path] proxy が受け取ったパス。
  /// [query] クエリ文字列。
  /// [fragment] フラグメント。
  ///
  /// Returns: upstream URI。解決できない場合は `null`。
  Uri? _tryBuildUpstreamUriFromPathAndQuery({
    required String path,
    String query = '',
    String fragment = '',
  }) {
    if (_isMirroredOriginPath(path)) {
      // 許可していない origin を設定済み origin へ素通しさせない
      return _tryResolveMirroredUpstreamUri(
        path: path,
        query: query,
        fragment: fragment,
      );
    }

    final originUri = _configuredOriginUri;
    if (originUri == null) {
      return null;
    }

    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final originBase =
        originUri.replace(query: null, fragment: null).toString();
    final baseWithoutTrailingSlash = originBase.endsWith('/')
        ? originBase.substring(0, originBase.length - 1)
        : originBase;
    final querySuffix = query.isNotEmpty ? '?$query' : '';
    final fragmentSuffix = fragment.isNotEmpty ? '#$fragment' : '';
    return Uri.parse(
      '$baseWithoutTrailingSlash$normalizedPath$querySuffix$fragmentSuffix',
    );
  }

  /// upstream URI から対応する proxy URI を構築します。
  Uri? _buildProxyUriFromUpstreamUri(Uri upstreamUri) {
    if (!_isSameOriginAsConfiguredOrigin(upstreamUri)) {
      return null;
    }

    final proxyPort = _activeProxyPort;
    if (proxyPort == null) {
      return null;
    }

    final originUri = _configuredOriginUri;
    if (originUri == null) {
      return null;
    }

    final proxyPath =
        _stripConfiguredOriginPathPrefix(upstreamUri.path, originUri.path);
    if (proxyPath == null) {
      return null;
    }

    final configuredHost =
        (_config?.host.isNotEmpty ?? false) ? _config!.host : '127.0.0.1';
    final querySuffix =
        upstreamUri.query.isNotEmpty ? '?${upstreamUri.query}' : '';
    final fragmentSuffix =
        upstreamUri.fragment.isNotEmpty ? '#${upstreamUri.fragment}' : '';
    return Uri.parse(
      'http://$configuredHost:$proxyPort$proxyPath$querySuffix$fragmentSuffix',
    );
  }

  /// ミラー対象 origin を比較用に正規化します。
  ///
  /// [origin] 設定に書かれた origin。
  ///
  /// Returns: scheme と host を小文字化し、パス以降を落とした URI。
  ///   origin として解釈できない場合は `null`。
  Uri? _tryNormalizeMirroredOrigin(String origin) {
    final trimmedOrigin = origin.trim();
    if (trimmedOrigin.isEmpty) {
      return null;
    }

    final parsedOrigin = Uri.tryParse(trimmedOrigin);
    if (parsedOrigin == null ||
        !_isHttpScheme(parsedOrigin.scheme.toLowerCase()) ||
        parsedOrigin.host.isEmpty) {
      return null;
    }

    // origin はスキーム、ホスト、ポートだけを指す。パスやクエリを許すと
    // 一致判定の意味が変わるため、含む値は設定の誤りとして扱う。
    if ((parsedOrigin.path.isNotEmpty && parsedOrigin.path != '/') ||
        parsedOrigin.hasQuery ||
        parsedOrigin.hasFragment ||
        parsedOrigin.userInfo.isNotEmpty) {
      return null;
    }

    return Uri(
      scheme: parsedOrigin.scheme.toLowerCase(),
      host: parsedOrigin.host.toLowerCase(),
      port: parsedOrigin.hasPort ? parsedOrigin.port : null,
    );
  }

  /// 指定 URI がミラー対象 origin かどうかを返します。
  ///
  /// [targetUri] 判定する URI。
  ///
  /// Returns: scheme、host、実効ポートがすべて一致する場合は `true`。
  bool _isMirroredOrigin(Uri targetUri) {
    if (_mirroredOrigins.isEmpty) {
      return false;
    }

    final scheme = targetUri.scheme.toLowerCase();
    final host = targetUri.host.toLowerCase();
    final port = _effectivePort(targetUri);

    return _mirroredOrigins.any((origin) =>
        origin.scheme == scheme &&
        origin.host == host &&
        _effectivePort(origin) == port);
  }

  /// ミラー中継のパスかどうかを返します。
  ///
  /// [path] 判定するパス。
  ///
  /// Returns: 中継用の接頭辞で始まる場合は `true`。
  bool _isMirroredOriginPath(String path) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    return normalizedPath == _mirroredOriginPathPrefix ||
        normalizedPath.startsWith('$_mirroredOriginPathPrefix/');
  }

  /// ミラー中継のパスから upstream URI を復元します。
  ///
  /// [path] proxy が受け取ったパス。
  /// [query] クエリ文字列。
  /// [fragment] フラグメント。
  ///
  /// Returns: 復元した upstream URI。形式が違う場合や許可していない origin を
  ///   指す場合は `null`。
  Uri? _tryResolveMirroredUpstreamUri({
    required String path,
    String query = '',
    String fragment = '',
  }) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    if (!_isMirroredOriginPath(normalizedPath)) {
      return null;
    }

    final remainder =
        normalizedPath.substring(_mirroredOriginPathPrefix.length);
    if (!remainder.startsWith('/')) {
      return null;
    }

    final segments = remainder.substring(1).split('/');
    if (segments.length < 2 || segments[0].isEmpty || segments[1].isEmpty) {
      return null;
    }

    final String scheme;
    final String authority;
    try {
      scheme = Uri.decodeComponent(segments[0]).toLowerCase();
      authority = Uri.decodeComponent(segments[1]).toLowerCase();
    } catch (_) {
      // 壊れたパーセントエンコードは復号できない。遷移解決からも呼ばれるため、
      // 例外を投げずに対象外として扱う。
      return null;
    }

    // 3 要素目以降は元の資源のパス。区切りで分解しただけなので復号しない。
    final resourcePath =
        segments.length > 2 ? '/${segments.sublist(2).join('/')}' : '/';
    final querySuffix = query.isNotEmpty ? '?$query' : '';
    final fragmentSuffix = fragment.isNotEmpty ? '#$fragment' : '';

    final upstreamUri = Uri.tryParse(
      '$scheme://$authority$resourcePath$querySuffix$fragmentSuffix',
    );
    if (upstreamUri == null || !_isMirroredOrigin(upstreamUri)) {
      return null;
    }

    // `user@host` の形は host が一致していても認証情報として中継先へ送られる。
    // 要求元が任意に指定できるため、origin だけを指す形に限る。
    if (upstreamUri.userInfo.isNotEmpty) {
      return null;
    }

    // proxy 自身を指す中継は自分への転送になり、入れ子にすると際限なく
    // 段数が増える。設定として意味も無いため受け付けない。
    if (_isProxyEndpointUri(upstreamUri)) {
      return null;
    }

    return upstreamUri;
  }

  /// upstream URI をミラー中継のパスへ変換します。
  ///
  /// 元の origin をパスの一部として保つため、その資源が持つ相対 URL は
  /// 同じ origin 配下へ解決されます。
  ///
  /// [upstreamUri] 変換する upstream URI。
  ///
  /// Returns: proxy が受け付けるパス。ミラー対象外の場合は `null`。
  String? _buildMirroredProxyPath(Uri upstreamUri) {
    if (!_isMirroredOrigin(upstreamUri)) {
      return null;
    }

    final scheme = upstreamUri.scheme.toLowerCase();
    final host = upstreamUri.host.toLowerCase();
    final port = _effectivePort(upstreamUri);
    final authority =
        port == _defaultPortForScheme(scheme) ? host : '$host:$port';
    final resourcePath = upstreamUri.path.isEmpty ? '/' : upstreamUri.path;
    final querySuffix =
        upstreamUri.query.isNotEmpty ? '?${upstreamUri.query}' : '';
    final fragmentSuffix =
        upstreamUri.fragment.isNotEmpty ? '#${upstreamUri.fragment}' : '';

    return '$_mirroredOriginPathPrefix/$scheme/$authority'
        '$resourcePath$querySuffix$fragmentSuffix';
  }

  /// upstream URI からミラー中継の proxy URI を構築します。
  ///
  /// [upstreamUri] 変換する upstream URI。
  ///
  /// Returns: WebView へ渡せる proxy URI。構築できない場合は `null`。
  Uri? _buildMirroredProxyUri(Uri upstreamUri) {
    final proxyPath = _buildMirroredProxyPath(upstreamUri);
    if (proxyPath == null) {
      return null;
    }

    final proxyPort = _activeProxyPort;
    if (proxyPort == null) {
      return null;
    }

    final configuredHost = (_config?.host.isNotEmpty ?? false)
        ? _config!.host
        : _defaultLoopbackHost;

    return Uri.tryParse('http://$configuredHost:$proxyPort$proxyPath');
  }

  /// 取得対象にならない参照 URL かどうかを返します。
  ///
  /// [rawUrl] HTML に書かれていた URL。
  ///
  /// Returns: フラグメントや `data:` など取得できない場合は `true`。
  bool _isNonFetchableReferenceUrl(String rawUrl) {
    return rawUrl.startsWith('#') ||
        rawUrl.startsWith('data:') ||
        rawUrl.startsWith('javascript:') ||
        rawUrl.startsWith('mailto:') ||
        rawUrl.startsWith('blob:');
  }

  /// origin の base path を upstream path から取り除き proxy path を返します。
  String? _stripConfiguredOriginPathPrefix(
      String upstreamPath, String originPath) {
    final normalizedUpstreamPath = upstreamPath.isEmpty ? '/' : upstreamPath;
    final normalizedOriginPath = _normalizeOriginBasePath(originPath);
    if (normalizedOriginPath == '/') {
      return normalizedUpstreamPath.startsWith('/')
          ? normalizedUpstreamPath
          : '/$normalizedUpstreamPath';
    }

    if (normalizedUpstreamPath == normalizedOriginPath ||
        normalizedUpstreamPath == '$normalizedOriginPath/') {
      return '/';
    }

    if (!normalizedUpstreamPath.startsWith('$normalizedOriginPath/')) {
      return null;
    }

    final strippedPath =
        normalizedUpstreamPath.substring(normalizedOriginPath.length);
    return strippedPath.startsWith('/') ? strippedPath : '/$strippedPath';
  }

  /// origin の base path を比較用に正規化します。
  String _normalizeOriginBasePath(String originPath) {
    if (originPath.isEmpty || originPath == '/') {
      return '/';
    }

    return originPath.endsWith('/') && originPath.length > 1
        ? originPath.substring(0, originPath.length - 1)
        : originPath;
  }

  /// ドロップされたリクエスト履歴を保存します。
  ///
  /// [data] は元のキューデータです。
  /// [statusCode] はドロップ時の HTTP ステータスです。
  /// [dropReason] はドロップ理由です。
  /// [errorMessage] は記録する詳細メッセージです。
  ///
  /// 履歴のロックの中で記録し、保持上限を超えた分を取り除きます。上限の処理に
  /// 失敗しても、記録した結果は変えずにイベントで知らせます。
  ///
  /// Returns: 記録した場合は `true`。保存領域が使えない場合は `false`。
  ///
  /// Throws:
  ///   * [TimeoutException] 履歴のロックを上限時間内に取得できなかった場合。
  Future<bool> _recordDroppedRequest(
    Map data, {
    required int statusCode,
    required String dropReason,
    required String errorMessage,
  }) {
    return _recordDroppedRequests([
      (
        data: data,
        statusCode: statusCode,
        dropReason: dropReason,
        errorMessage: errorMessage,
      ),
    ]);
  }

  /// ドロップされたリクエスト履歴をまとめて保存します。
  ///
  /// 履歴のロックを 1 回だけ取ってまとめて書き込み、保持上限の判定も 1 回に
  /// します。上限の処理に失敗しても、記録した結果は変えずにイベントで知らせます。
  ///
  /// [records] 記録する内容（元のキューデータ、ドロップ時の HTTP ステータス、
  ///   ドロップ理由、詳細メッセージ）。
  ///
  /// Returns: 記録した場合は `true`。保存領域が使えない場合は、何も記録せずに
  ///   `false`。
  ///
  /// Throws:
  ///   * [TimeoutException] 履歴のロックを上限時間内に取得できなかった場合。
  Future<bool> _recordDroppedRequests(
    List<_DroppedRequestRecord> records,
  ) async {
    if (records.isEmpty) {
      return true;
    }

    final droppedAt = DateTime.now().toIso8601String();
    return _droppedRequestLock.synchronized(() async {
      final box = _droppedRequestBox;
      // 停止処理と競合した場合は閉じた保存領域へ書き込まない
      if (box == null || !box.isOpen) {
        return false;
      }

      final droppedEntries = <String, Map<String, Object>>{};
      for (final record in records) {
        var key = _generateUniqueStorageKey(box, _legacyDroppedRequestBox);
        while (droppedEntries.containsKey(key)) {
          key = _generateUniqueStorageKey(box, _legacyDroppedRequestBox);
        }
        final idempotencyKey = record.data['idempotencyKey'] as String?;
        final acceptedAt = _resolveQueuedAcceptedAt(record.data);
        droppedEntries[key] = {
          'url': record.data['url'] as String? ?? '',
          'method': record.data['method'] as String? ?? 'GET',
          'droppedAt': droppedAt,
          'dropReason': record.dropReason,
          'statusCode': record.statusCode,
          'errorMessage': record.errorMessage,
          'acknowledged': false,
          // 画面が送った要求の行方をキーで照会できるよう残す
          if (idempotencyKey != null) 'idempotencyKey': idempotencyKey,
          if (acceptedAt != null) 'acceptedAt': acceptedAt,
        };
      }

      await box.putAll(droppedEntries);
      _unacknowledgedDroppedCount = null;

      try {
        await _enforceDroppedRequestLimits(box);
      } catch (error) {
        _emitRetentionError(error);
      }
      return true;
    }, timeout: _storageLockTimeout);
  }

  /// リクエストを隔離領域へ退避し、キューから取り除きます。
  ///
  /// 本文を含むキューデータをそのまま保持するため、原因を解消したあとに
  /// [retryQuarantinedRequest] で再送できます。隔離のロックの中で退避し、退避した
  /// 直後（保持上限の判定より前）にキューから取り除きます。ロックを待つ間に停止して
  /// キューが閉じていた場合は退避しません。キューに残したまま隔離すると、次の起動で
  /// 同じ要求を二重に隔離するためです。保持上限を超えた分はドロップ履歴へ移します。
  /// 上限の処理に失敗しても、退避した結果は変えずにイベントで知らせます。
  ///
  /// 1 件で [ProxyConfig.quarantineMaxBytes] を超える場合は、既存の隔離を
  /// 追い出さず、隔離にも入れません。本文を持たないドロップ履歴へ
  /// `quarantine_too_large` として記録してから、キューから取り除きます。
  ///
  /// [data] 退避するキューデータ。
  /// [statusCode] 上流から返されたステータスコード。
  /// [reason] 退避理由。
  /// [errorMessage] 詳細なエラーメッセージ。
  /// [responseBodyPreview] 残す応答本文の先頭。残さない場合は `null`。
  ///   合計バイト数の上限の判定に含めます。先頭を含めると 1 件で上限を
  ///   超える場合は、先頭を外して判定し直します。
  /// [queueBox] 取り除く記録があるキューの保存領域。
  /// [queueKey] 取り除く記録のキュー ID。
  ///
  /// Returns: 退避に使用した ID と、大きすぎて履歴へ記録したかどうか。
  ///   保存領域が使えない場合は、ID が `null` で記録もしていません。
  ///
  /// Throws:
  ///   * [TimeoutException] 隔離または履歴のロックを上限時間内に取得できなかった場合。
  Future<({String? quarantineId, bool tooLarge})> _quarantineRequest(
    Map data, {
    required int statusCode,
    required String reason,
    required String errorMessage,
    String? responseBodyPreview,
    required Box queueBox,
    required Object queueKey,
  }) {
    return _quarantineLock.synchronized(() async {
      final box = _quarantinedRequestBox;
      // 停止処理と競合した場合は閉じた保存領域へ書き込まない
      if (box == null || !box.isOpen || !queueBox.isOpen) {
        return (quarantineId: null, tooLarge: false);
      }

      final quarantinedData = Map<String, dynamic>.from(data);
      quarantinedData['quarantinedAt'] = DateTime.now().toIso8601String();
      quarantinedData['statusCode'] = statusCode;
      quarantinedData['reason'] = reason;
      quarantinedData['errorMessage'] = errorMessage;
      if (responseBodyPreview != null) {
        quarantinedData['responseBodyPreview'] = responseBodyPreview;
      }

      final maxBytes = _config?.quarantineMaxBytes ?? 0;
      if (maxBytes > 0 &&
          responseBodyPreview != null &&
          _estimateQuarantinedSize(quarantinedData) > maxBytes) {
        // 調べるための応答本文のせいで、送り直せる要求を失わないよう外す
        quarantinedData.remove('responseBodyPreview');
      }
      if (maxBytes > 0 &&
          _estimateQuarantinedSize(quarantinedData) > maxBytes) {
        final recorded = await _recordDroppedRequest(
          data,
          statusCode: statusCode,
          dropReason: _quarantineTooLargeDropReason,
          errorMessage: errorMessage,
        );
        if (recorded && queueBox.isOpen) {
          await queueBox.delete(queueKey);
        }
        return (quarantineId: null, tooLarge: recorded);
      }

      final key = _generateUniqueStorageKey(box, _legacyQuarantineBox);
      await box.put(key, quarantinedData);
      if (queueBox.isOpen) {
        await queueBox.delete(queueKey);
      }

      try {
        await _enforceQuarantineLimits(box, protectedKey: key);
      } catch (error) {
        _emitRetentionError(error);
      }
      return (quarantineId: key, tooLarge: false);
    }, timeout: _storageLockTimeout);
  }

  /// 隔離データを [QuarantinedRequest] へ変換します。
  ///
  /// [id] 隔離領域内での識別子。
  /// [data] 保存されている隔離データ。
  /// [pendingMigration] 移行を待っている旧平文隔離の項目かどうか。
  ///
  /// Returns: 変換した隔離リクエスト情報。
  QuarantinedRequest _mapToQuarantinedRequest(
    String id,
    Map data, {
    bool pendingMigration = false,
  }) {
    final now = DateTime.now();

    return QuarantinedRequest(
      id: id,
      pendingMigration: pendingMigration,
      url: data['url'] as String? ?? '',
      method: data['method'] as String? ?? 'GET',
      quarantinedAt:
          DateTime.tryParse(data['quarantinedAt'] as String? ?? '') ?? now,
      queuedAt: DateTime.tryParse(data['queuedAt'] as String? ?? '') ?? now,
      acceptedAt:
          DateTime.tryParse(_resolveQueuedAcceptedAt(data) ?? '') ?? now,
      reason: data['reason'] as String? ?? 'dropped',
      statusCode: data['statusCode'] as int? ?? 0,
      errorMessage: data['errorMessage'] as String? ?? '',
      idempotencyKey: data['idempotencyKey'] as String?,
      responseBodyPreview: data['responseBodyPreview'] as String?,
    );
  }

  /// ファイルパスからMIMEタイプを取得します。
  ///
  /// [path] ファイルパス。
  ///
  /// Returns: MIMEタイプ文字列。
  String _getMimeType(String path) {
    final extension = path.toLowerCase().split('.').last;

    const mimeTypes = {
      'html': 'text/html; charset=utf-8',
      'css': 'text/css; charset=utf-8',
      'js': 'application/javascript; charset=utf-8',
      'json': 'application/json; charset=utf-8',
      'png': 'image/png',
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'gif': 'image/gif',
      'svg': 'image/svg+xml',
      'ico': 'image/x-icon',
      'woff': 'font/woff',
      'woff2': 'font/woff2',
      'ttf': 'font/ttf',
      'eot': 'application/vnd.ms-fontobject',
      'pdf': 'application/pdf',
      'txt': 'text/plain; charset=utf-8',
    };

    return mimeTypes[extension] ?? 'application/octet-stream';
  }
}

/// 並行性制御用のセマフォクラス。
///
/// 同時実行数を制限するために使用します。上流への同時接続数の制限と
/// ウォームアップの並列度制御に使っています。
///
/// このクラスは proxy の内部実装を目的としています。ライブラリ本体に
/// 定義しているため参照できますが、将来の版で非公開へ移す可能性があるため
/// 利用側のコードからの依存は推奨しません。
class Semaphore {
  /// 最大同時実行数。
  final int maxCount;

  /// 現在利用可能なリソース数。
  int _currentCount;

  /// 待機中のCompleterキュー。
  final Queue<Completer<void>> _waitQueue = Queue<Completer<void>>();

  /// 指定した最大同時実行数でセマフォを初期化します。
  ///
  /// [maxCount] 最大同時実行数。
  Semaphore(this.maxCount) : _currentCount = maxCount;

  /// セマフォを取得します（タイムアウト付き）。
  ///
  /// [timeout] 最大待機時間。デフォルトは30秒。
  /// リソースが利用可能な場合は即座に返却し、
  /// 利用不可な場合は待機キューに登録して待機します。
  /// タイムアウト時は例外を投げます。
  Future<void> acquire({Duration timeout = const Duration(seconds: 30)}) async {
    if (_currentCount > 0) {
      _currentCount--;
      return;
    }

    final completer = Completer<void>();
    _waitQueue.add(completer);
    try {
      await completer.future.timeout(timeout, onTimeout: () {
        // タイムアウト時はキューから削除
        _waitQueue.remove(completer);
        throw TimeoutException('セマフォの取得が${timeout.inSeconds}秒でタイムアウトしました');
      });
    } catch (e) {
      rethrow;
    }
  }

  /// セマフォを解放します。
  ///
  /// 待機中のCompleterがある場合はそれを完了させ、
  /// ない場合は利用可能リソース数を増加します。
  void release() {
    if (_waitQueue.isNotEmpty) {
      final completer = _waitQueue.removeFirst();
      completer.complete();
    } else {
      _currentCount++;
    }
  }
}

/// 保存領域の初期化の段階の結果です。
///
/// 共有する Future を失敗させると、別の error zone から待つ呼び出しに失敗が
/// 伝わらず、待ったまま完了しません。そこで失敗も値として持ち、待つ側の zone で
/// 投げ直します。
class _StageOutcome<T> {
  /// 成功した結果を生成します。
  ///
  /// [value] 段階の戻り値。
  const _StageOutcome.success(this.value)
      : error = null,
        stackTrace = null;

  /// 失敗した結果を生成します。
  ///
  /// [error] 段階で起きたエラー。
  /// [stackTrace] エラーのスタックトレース。
  const _StageOutcome.failure(Object this.error, StackTrace this.stackTrace)
      : value = null;

  /// 成功した場合の戻り値。
  final T? value;

  /// 失敗した場合のエラー。
  final Object? error;

  /// 失敗した場合のスタックトレース。
  final StackTrace? stackTrace;

  /// 成功した場合は戻り値を返し、失敗した場合はエラーを投げ直します。
  ///
  /// Returns: 段階の戻り値。
  T unwrap() {
    final failure = error;
    if (failure != null) {
      Error.throwWithStackTrace(failure, stackTrace!);
    }
    return value as T;
  }
}

/// 隔離の記録を操作した結果です。
enum _QuarantineOperationResult {
  /// 操作しました。
  done,

  /// 該当する記録がありません。
  notFound,

  /// 移行を待っている旧平文 Box の記録のため、操作できません。
  pendingMigration,
}

/// ドロップ履歴へ記録する内容です。
///
/// 元のキューデータ、ドロップ時の HTTP ステータス、ドロップ理由、詳細な
/// メッセージの組です。
typedef _DroppedRequestRecord = ({
  Map data,
  int statusCode,
  String dropReason,
  String errorMessage,
});

/// 隔離から取り除く記録と、ドロップ履歴に残す理由の組です。
typedef _QuarantineEviction = ({StoredEntry entry, String dropReason});

/// 受け取ったバイト列を、合計の大きさの上限を確かめながら貯める受け口。
///
/// gzip の解凍器の出力先に使い、上限を超えた時点で例外を送出して解凍を
/// 打ち切ります。
class _LimitedBytesSink implements Sink<List<int>> {
  /// 上限を [maxBytes] として作ります。
  ///
  /// [maxBytes] 貯められる合計の大きさ。
  _LimitedBytesSink(this.maxBytes);

  /// 貯められる合計の大きさ。
  final int maxBytes;

  /// 貯めたバイト列。
  final BytesBuilder _builder = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (_builder.length + data.length > maxBytes) {
      throw StateError('decompressed body exceeds $maxBytes bytes');
    }
    _builder.add(data);
  }

  @override
  void close() {}

  /// 貯めたバイト列を取り出します。
  ///
  /// Returns: 貯めたバイト列。
  Uint8List takeBytes() => _builder.takeBytes();
}
