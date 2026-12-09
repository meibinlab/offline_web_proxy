/// プロキシサーバのイベント情報を表すクラス（リアルタイム監視用）
class ProxyEvent {
  /// イベントタイプ
  final ProxyEventType type;

  /// 関連するURL
  final String url;

  /// イベント発生日時
  final DateTime timestamp;

  /// 追加情報
  final Map<String, dynamic> data;

  const ProxyEvent({
    required this.type,
    required this.url,
    required this.timestamp,
    required this.data,
  });

  @override
  String toString() {
    return 'ProxyEvent{type: $type, url: $url, time: $timestamp}';
  }
}

/// プロキシイベントの種別
enum ProxyEventType {
  /// サーバ開始
  serverStarted,

  /// サーバ停止
  serverStopped,

  /// リクエスト受信
  requestReceived,

  /// 上流 redirect を解決して処理
  redirectHandled,

  /// キャッシュヒット
  cacheHit,

  /// キャッシュミス
  ///
  /// 現在は、利用者ごとに保存した応答の持ち主が現在の持ち主と一致しない
  /// （持ち主がまだ無い間の印を含めて等値で比べる）ため、キャッシュから
  /// 返さなかった場合だけ発行します。`data['reason']` は `ownerMismatch`
  /// です。記録が無いだけのミスでは発行しません。
  cacheMiss,

  /// Staleキャッシュ使用
  cacheStaleUsed,

  /// 応答の保存を見送った
  ///
  /// `data['reason']` に理由が入ります。`forceCachePaths` の安全側の除外
  /// （`set-cookie`・`vary`・`authorization`）と、本文だけで
  /// `ProxyConfig.cacheMaxSize` を超えた場合（`cacheMaxSize`）と、起動の後に
  /// 応答キャッシュを開いている間に、開き終わってから保存するよう預けた応答の
  /// 合計が上限（16 MiB）を超えた場合（`cacheOpening`）と、
  /// `ProxyConfig.cacheUserScopedResponses` が `false` で利用者ごとの応答を
  /// 保存しなかった場合（`userScoped`）と、取得している間か保存を待っている
  /// 間にログインが始まったか持ち主が変わったため、利用者ごとの応答を
  /// 保存しなかった場合（`ownerChanged`）です。
  cacheSkipped,

  /// リクエストキューイング
  requestQueued,

  /// キュー送信完了
  queueDrained,

  /// キュー再送を 1 件試行した結果
  queueResendAttempted,

  /// リクエストドロップ
  requestDropped,

  /// リクエストを隔離領域へ退避
  requestQuarantined,

  /// ネットワーク復旧
  networkOnline,

  /// ネットワーク切断
  networkOffline,

  /// キャッシュクリア（`clearCache()` で全件を削除した）
  cacheCleared,

  /// `ProxyConfig.cacheMaxSize` を超えたため、古い応答を削除した
  ///
  /// `data` には `reason`（`cacheMaxSize`）、`evictedCount`（件数）、
  /// `evictedBytes`（本文の大きさ）が入ります。
  cacheEvicted,

  /// エラー発生
  errorOccurred,

  /// 稼働確認に失敗し復旧できなかった
  serverUnavailable,

  /// 再バインドにより復旧した
  serverRecovered,

  /// 上流へ到達できないと判定し、転送を停止した
  upstreamCircuitOpened,

  /// 上流への到達を確認し、転送を再開した
  upstreamCircuitClosed,

  /// 暗号化鍵と合わない、または壊れた Cookie の暗号化 Box を破棄した
  ///
  /// `data['reason']` に `StorageIntegrityFailure` の名前が入ります。
  /// 照合では問題が無くても Hive が開けない Box（途中の記録が壊れている）は、
  /// `corrupted` として破棄します。破棄した後は再ログインが必要です。
  cookieStorageDiscarded,

  /// キューから送った要求が、認証が必要を示す応答を返したため、キューの送信を
  /// 一時停止した
  ///
  /// `ProxyConfig.authRequiredStatusCodes` を指定した場合だけ発行します。
  /// 一時停止するたびに 1 回です。`url` は要求の URL、`data` には
  /// `statusCode`（上流が返した値）、`idempotencyKey`、`queueId`（キュー上の
  /// キー）が入ります。ログインし直した後に `resumeQueue()` を呼ぶか、
  /// `ProxyConfig.authResumePaths` のログインを成功させると再開します。
  authenticationRequired,
}
