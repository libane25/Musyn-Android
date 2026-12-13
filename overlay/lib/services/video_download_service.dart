import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:newpipeextractor_dart/newpipeextractor_dart.dart';
import 'package:musyn/constants/clients.dart';
import 'package:musyn/services/common_services.dart';
import 'package:musyn/services/io_service.dart';
import 'package:musyn/services/download_transfer.dart';
import 'package:musyn/services/logger_service.dart';
import 'package:musyn/services/youtube_client.dart';
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// A YouTube video as shown in the Videos tab. Decoupled from the
/// youtube_explode_dart [Video] type so the UI and the offline registry can
/// share one small model.
class MusynVideo {
  const MusynVideo({
    required this.id,
    required this.title,
    required this.author,
    required this.thumbnailUrl,
    this.durationSeconds,
    this.isLive = false,
  });

  factory MusynVideo.fromSearchResult(Video video) => MusynVideo(
    id: video.id.value,
    title: video.title,
    author: video.author,
    thumbnailUrl: video.thumbnails.highResUrl,
    durationSeconds: video.duration?.inSeconds,
    isLive: video.isLive,
  );

  final String id;
  final String title;
  final String author;
  final String thumbnailUrl;
  final int? durationSeconds;
  final bool isLive;
}

/// One downloadable/streamable muxed (audio + video) stream option.
class VideoStreamOption {
  const VideoStreamOption({
    required this.url,
    required this.width,
    required this.height,
    required this.container,
    required this.qualityLabel,
    required this.sizeBytes,
    required this.bitrateKbps,
    this.isHls = false,
    this.info,
  });

  final Uri url;
  final int width;
  final int height;

  /// Container name usable as a file extension, e.g. `mp4`.
  final String container;
  final String qualityLabel;

  /// Exact size for muxed streams, an approximation for HLS, 0 if unknown.
  final int sizeBytes;
  final double bitrateKbps;
  final bool isHls;

  /// The underlying stream metadata, needed to download through
  /// youtube_explode_dart. Null in unit tests / pure selection logic.
  final StreamInfo? info;

  bool get isMp4 => container.toLowerCase() == 'mp4';
}

/// A resolved stream plus the HTTP headers its URL is tied to. YouTube's CDN
/// binds stream URLs to the InnerTube client identity (notably the
/// User-Agent) that minted them, so playback/download requests must reuse
/// these headers or they can fail with HTTP 403.
class ResolvedVideoStream {
  const ResolvedVideoStream({
    required this.option,
    required this.headers,
    this.client,
    this.sourceLabel = '',
  });

  final VideoStreamOption option;
  final Map<String, String> headers;

  /// InnerTube client that minted [option]'s URL, when resolved through
  /// youtube_explode_dart. Null for NewPipeExtractor streams, which are
  /// fetched over plain HTTP instead.
  final YoutubeApiClient? client;

  /// Short diagnostic label, e.g. `IOS HLS` or `ANDROID MP4 360p`.
  /// Shown in the player's error detail so a screenshot identifies
  /// which candidate failed.
  final String sourceLabel;
}

/// Diagnostic label for a resolved candidate. Pure, for unit tests.
String streamSourceLabel(String source, VideoStreamOption option) {
  final kind = option.isHls ? 'HLS' : option.container.toUpperCase();
  final quality = option.qualityLabel.trim();
  return quality.isEmpty || quality == 'HLS'
      ? '$source $kind'
      : '$source $kind $quality';
}

/// Whether [option] should be handed to the player as HLS. Pure.
bool isHlsOption(VideoStreamOption option) =>
    option.isHls ||
    option.container.toLowerCase() == 'm3u8' ||
    option.url.path.toLowerCase().endsWith('.m3u8');

/// One choice in the download options sheet: a resolved stream plus how
/// to present it. [kind] is [DownloadedVideo.kindVideo] or
/// [DownloadedVideo.kindAudio].
class VideoDownloadOption {
  const VideoDownloadOption({
    required this.kind,
    required this.label,
    required this.resolved,
  });

  final String kind;

  /// e.g. `Video · 720p MP4` or `Audio · M4A 128 kbps`.
  final String label;
  final ResolvedVideoStream resolved;

  bool get isAudio => kind == DownloadedVideo.kindAudio;
}

/// Byte range for one chunk of a ranged download: [start] inclusive,
/// [end] inclusive, or null for "to the end of the file".
typedef DownloadChunkRange = ({int start, int? end});

/// Plans the next ranged-download chunk. Returns null when [offset] is at
/// or past [totalBytes] (download complete). Pure, for unit tests.
DownloadChunkRange? planDownloadChunk(
  int offset, {
  int? totalBytes,
  int chunkBytes = 8 * 1024 * 1024,
}) {
  if (totalBytes != null && offset >= totalBytes) return null;
  var end = offset + chunkBytes - 1;
  if (totalBytes != null && end >= totalBytes) end = totalBytes - 1;
  return (start: offset, end: end);
}

/// Total size parsed from a `Content-Range: bytes 0-1023/123456` header.
/// Returns null when absent or the total is `*`.
int? parseContentRangeTotal(String? header) {
  if (header == null) return null;
  final match = RegExp(r'/\s*(\d+)\s*$').firstMatch(header);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// Normalizes an audio format suffix/name to a file extension, preferring
/// `m4a` for MP4 audio (what players and the user expect).
String normalizeAudioContainer(String? formatSuffix, String? formatName) {
  for (final raw in [formatSuffix, formatName]) {
    if (raw == null) continue;
    final value = raw.toLowerCase().replaceAll('.', '').trim();
    if (value.isEmpty) continue;
    if (value.contains('m4a') ||
        value.contains('mp4') ||
        value.contains('mpeg') ||
        value.contains('aac')) {
      return 'm4a';
    }
    if (value.contains('webm') || value.contains('opus')) return 'webm';
    if (value.contains('mp3')) return 'mp3';
    final cleaned = value.replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (cleaned.isNotEmpty) return cleaned;
  }
  return 'm4a';
}

/// Sorts download options for the sheet: videos first (MP4 before other
/// containers at the same height, highest first), then audio (M4A first,
/// highest bitrate first). Pure, for unit tests.
List<VideoDownloadOption> sortDownloadOptions(
  List<VideoDownloadOption> options,
) {
  final sorted = [...options];
  sorted.sort((a, b) {
    if (a.isAudio != b.isAudio) return a.isAudio ? 1 : -1;
    final ao = a.resolved.option;
    final bo = b.resolved.option;
    if (!a.isAudio) {
      final byHeight = bo.height.compareTo(ao.height);
      if (byHeight != 0) return byHeight;
      if (ao.isMp4 != bo.isMp4) return ao.isMp4 ? -1 : 1;
      return bo.bitrateKbps.compareTo(ao.bitrateKbps);
    }
    final aM4a = ao.container == 'm4a';
    final bM4a = bo.container == 'm4a';
    if (aM4a != bM4a) return aM4a ? -1 : 1;
    return bo.bitrateKbps.compareTo(ao.bitrateKbps);
  });
  return sorted;
}

/// Height in pixels parsed from a NewPipeExtractor resolution label such
/// as `720p60` or `360p`. Returns 0 when the label has no leading number.
int parseVideoResolutionHeight(String? resolution) {
  if (resolution == null) return 0;
  final match = RegExp(r'^\s*(\d+)').firstMatch(resolution);
  return match == null ? 0 : int.parse(match.group(1)!);
}

/// Normalizes a NewPipeExtractor format suffix/name (e.g. `mp4`,
/// `MPEG_4`, `webm`) to a container usable as a file extension.
String normalizeVideoContainer(String? formatSuffix, String? formatName) {
  for (final raw in [formatSuffix, formatName]) {
    if (raw == null) continue;
    final value = raw.toLowerCase().replaceAll('.', '').trim();
    if (value.isEmpty) continue;
    if (value.contains('mp4') || value.contains('mpeg')) return 'mp4';
    if (value.contains('webm')) return 'webm';
    if (value.contains('3gp')) return '3gp';
    final cleaned = value.replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (cleaned.isNotEmpty) return cleaned;
  }
  return 'mp4';
}

/// Picks the best muxed stream.
///
/// Direct muxed streams always win over HLS: HLS manifests from the
/// music-oriented InnerTube clients can render audio-only in ExoPlayer, so
/// HLS is only a fallback when no direct muxed stream exists. Within the
/// direct streams MP4 is preferred (it plays everywhere, online and
/// offline), then the highest resolution. Downloads never use HLS.
VideoStreamOption? selectBestVideoStream(
  List<VideoStreamOption> options, {
  required bool forDownload,
  bool preferHls = false,
}) {
  // iOS playback prefers HLS: AVPlayer plays it natively, while direct
  // muxed googlevideo URLs are bound to the requesting client's
  // identity and get rejected when AVPlayer fetches them. Downloads
  // never use HLS regardless.
  if (preferHls && !forDownload) {
    final hls = options.where((o) => o.isHls).toList();
    if (hls.isNotEmpty) {
      hls.sort((a, b) {
        final byHeight = b.height.compareTo(a.height);
        if (byHeight != 0) return byHeight;
        return b.bitrateKbps.compareTo(a.bitrateKbps);
      });
      return hls.first;
    }
  }
  final direct = options.where((o) => !o.isHls).toList();
  var candidates = direct.isNotEmpty
      ? direct
      : (forDownload ? <VideoStreamOption>[] : options.toList());
  if (candidates.isEmpty) return null;
  final mp4 = candidates.where((o) => o.isMp4).toList();
  if (mp4.isNotEmpty) candidates = mp4;
  candidates.sort((a, b) {
    final byHeight = b.height.compareTo(a.height);
    if (byHeight != 0) return byHeight;
    final byWidth = b.width.compareTo(a.width);
    if (byWidth != 0) return byWidth;
    return b.bitrateKbps.compareTo(a.bitrateKbps);
  });
  return candidates.first;
}

/// InnerTube clients tried, in order, when resolving a muxed video stream
/// for playback or download. The ANDROID client goes first: it returns a
/// muxed stream whose URL the CDN actually serves. ANDROID_VR also returns
/// a muxed stream, but its URL is PO-token enforced and answers HTTP 403,
/// so it is only a fallback (and [VideoDownloadService.resolveStream]
/// validates every URL before returning it, skipping dead ones). VISIONOS
/// and IOS return no muxed formats, only adaptive streams plus an HLS
/// manifest. The music playback chain is appended as a last resort.
List<YoutubeApiClient> videoPlaybackClients({bool ios = false}) {
  // On iOS the Apple clients go first: they return an HLS manifest
  // AVPlayer can play, whereas the ANDROID client's muxed MP4 URL is
  // bound to that client's identity and fails in AVPlayer even when a
  // validation probe with the bound headers succeeds.
  final clients = ios
      ? <YoutubeApiClient>[
          YoutubeApiClient.visionOs,
          YoutubeApiClient.ios,
          YoutubeApiClient.android,
          YoutubeApiClient.androidVr,
          YoutubeApiClient.safari,
          ...youtubeStreamClients(),
        ]
      : <YoutubeApiClient>[
          YoutubeApiClient.android,
          YoutubeApiClient.androidVr,
          YoutubeApiClient.visionOs,
          YoutubeApiClient.ios,
          YoutubeApiClient.safari,
          ...youtubeStreamClients(),
        ];
  final seen = <String>{};
  return [
    for (final client in clients)
      if (seen.add(
        client.payload['context']?['client']?['clientName']?.toString() ??
            client.hashCode.toString(),
      ))
        client,
  ];
}

/// Parses signatureTimestamp (STS) and visitorData out of a watch
/// page's ytCfg blob. Pure, for unit tests.
({String? sts, String? visitorData}) parseWatchPageTokens(String html) {
  final sts = RegExp(r'"STS":(\d+)').firstMatch(html)?.group(1);
  final visitorData =
      RegExp(r'"visitorData":"([^"]+)"').firstMatch(html)?.group(1);
  return (sts: sts, visitorData: visitorData);
}

/// Extracts the HLS master manifest URL from an InnerTube player
/// response, or null when the video is not playable or the client
/// returned no HLS manifest. Pure, for unit tests.
Uri? extractHlsManifestUrl(Map<String, dynamic> playerResponse) {
  final playability = playerResponse['playabilityStatus'];
  if (playability is Map && playability['status'] != 'OK') return null;
  final streamingData = playerResponse['streamingData'];
  if (streamingData is! Map) return null;
  final raw = streamingData['hlsManifestUrl']?.toString();
  if (raw == null || raw.isEmpty) return null;
  final url = Uri.tryParse(raw);
  return (url != null && url.hasScheme) ? url : null;
}

/// Summary of a player response's streamingData keys for diagnostics,
/// e.g. `keys: serverAbrStreamingUrl,adaptiveFormats` — confirms
/// SABR-only responses (no hlsManifestUrl, no direct formats) from a
/// screenshot. Truncated. Pure, for unit tests.
String streamingDataKeysSummary(Map<dynamic, dynamic> playerResponse) {
  final streamingData = playerResponse['streamingData'];
  if (streamingData is! Map) return 'keys: none';
  final keys = streamingData.keys.map((k) => k.toString()).join(',');
  final summary = 'keys: $keys';
  return summary.length > 90 ? '${summary.substring(0, 90)}…' : summary;
}

/// Result of extracting stream URLs from a YouTube watch page loaded
/// in a WebView (iOS fallback when InnerTube returns SABR-only
/// responses). Extraction only — the page is never shown and its
/// player never plays; playback uses Musyn's own player.
class WebViewStreamExtraction {
  const WebViewStreamExtraction({
    this.hlsUrl,
    this.muxedUrl,
    this.height = 0,
    this.container = 'mp4',
    this.detail = '',
  });

  final Uri? hlsUrl;
  final Uri? muxedUrl;
  final int height;
  final String container;

  /// Diagnostic detail (host, playability status, streamingData
  /// keys) shown when extraction finds nothing playable.
  final String detail;

  bool get hasStream => hlsUrl != null || muxedUrl != null;
}

/// Parses the JSON string returned by the WebView extraction script.
/// Tolerates the value arriving as a JSON string, an already-decoded
/// map, or garbage. Pure, for unit tests.
WebViewStreamExtraction parseWebViewExtraction(Object? raw) {
  Object? decoded = raw;
  if (raw is String) {
    var text = raw.trim();
    // Some platforms return the JS string JSON-encoded twice.
    if (text.startsWith('"') && text.endsWith('"')) {
      try {
        final inner = jsonDecode(text);
        if (inner is String) text = inner;
      } catch (_) {}
    }
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return WebViewStreamExtraction(detail: 'unparseable JS result');
    }
  }
  if (decoded is! Map) {
    return const WebViewStreamExtraction(detail: 'empty JS result');
  }
  Uri? usableUrl(Object? value) {
    if (value is! String || value.isEmpty) return null;
    final url = Uri.tryParse(value);
    return (url != null && url.hasScheme && url.host.isNotEmpty)
        ? url
        : null;
  }

  final mime = decoded['mime']?.toString() ?? '';
  final detailParts = <String>[
    if (decoded['host'] != null) '${decoded['host']}',
    if (decoded['status'] != null) '${decoded['status']}',
    if (decoded['keys'] is List)
      'keys: ${(decoded['keys'] as List).join(',')}',
    if (decoded['fetchKeys'] is List)
      'fetchKeys: ${(decoded['fetchKeys'] as List).join(',')}',
    if (decoded['error'] != null) '${decoded['error']}',
  ];
  var detail = detailParts.join(' ');
  if (detail.length > 110) detail = '${detail.substring(0, 110)}…';
  return WebViewStreamExtraction(
    hlsUrl: usableUrl(decoded['hls']),
    muxedUrl: usableUrl(decoded['muxed']),
    height: (decoded['height'] as num?)?.toInt() ?? 0,
    container: mime.contains('webm') ? 'webm' : 'mp4',
    detail: detail,
  );
}

/// Page-provided WebView extractor: loads the watch page offscreen
/// and returns extracted stream URLs, appending diagnostics to
/// [errors]. Supplied by the player page on iOS (WKWebView needs a
/// view hierarchy); null elsewhere.
typedef WebViewStreamExtractor =
    Future<WebViewStreamExtraction?> Function(
      String videoId,
      List<String> errors,
    );

/// Filesystem-safe file name for a downloaded video. The video id is always
/// appended so two videos with the same title never collide.
String sanitizeVideoFileName(String title, String videoId, String extension) {
  final safeId = videoId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
  var base = title
      .replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (base.length > 80) base = base.substring(0, 80).trim();
  if (base.isEmpty) base = 'video';
  final ext = extension.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toLowerCase();
  return '$base [$safeId].${ext.isEmpty ? 'mp4' : ext}';
}

String formatVideoBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text = unit == 0
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(value >= 100 ? 0 : 1);
  return '$text ${units[unit]}';
}

String formatVideoDuration(int? totalSeconds) {
  if (totalSeconds == null || totalSeconds < 0) return '';
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mm:$ss' : '$minutes:$ss';
}

/// Metadata for one offline video, persisted in the registry JSON file.
class DownloadedVideo {
  const DownloadedVideo({
    required this.id,
    required this.title,
    required this.author,
    required this.thumbnailUrl,
    required this.fileName,
    required this.sizeBytes,
    required this.downloadedAtMs,
    this.durationSeconds,
    this.qualityLabel = '',
    this.kind = kindVideo,
  });

  static const String kindVideo = 'video';
  static const String kindAudio = 'audio';

  factory DownloadedVideo.fromJson(Map<String, dynamic> json) =>
      DownloadedVideo(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? 'Video',
        author: json['author']?.toString() ?? '',
        thumbnailUrl: json['thumbnailUrl']?.toString() ?? '',
        fileName: json['fileName']?.toString() ?? '',
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        downloadedAtMs: (json['downloadedAtMs'] as num?)?.toInt() ?? 0,
        durationSeconds: (json['durationSeconds'] as num?)?.toInt(),
        qualityLabel: json['qualityLabel']?.toString() ?? '',
        // Registries written before audio downloads existed have no kind.
        kind: json['kind']?.toString() == kindAudio ? kindAudio : kindVideo,
      );

  final String id;
  final String title;
  final String author;
  final String thumbnailUrl;

  /// File name inside the videos directory (not a full path, so the registry
  /// survives the app container path changing between installs/updates).
  final String fileName;
  final int sizeBytes;
  final int downloadedAtMs;
  final int? durationSeconds;
  final String qualityLabel;

  /// [kindVideo] or [kindAudio]. A video can have one download of each.
  final String kind;

  bool get isAudio => kind == kindAudio;

  MusynVideo get asVideo => MusynVideo(
    id: id,
    title: title,
    author: author,
    thumbnailUrl: thumbnailUrl,
    durationSeconds: durationSeconds,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'author': author,
    'thumbnailUrl': thumbnailUrl,
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    'downloadedAtMs': downloadedAtMs,
    'durationSeconds': durationSeconds,
    'qualityLabel': qualityLabel,
    'kind': kind,
  };
}

/// Song map for registering a video's audio download as an offline
/// song (Downloaded Songs), matching the keys music downloads store.
/// Pure, for unit tests.
Map<String, dynamic> songMapForDownloadedAudio(MusynVideo video) => {
  'ytid': video.id,
  'title': video.title,
  'artist': video.author,
  'videoAuthor': video.author,
  'highResImage': video.thumbnailUrl,
  'image': video.thumbnailUrl,
  'duration': video.durationSeconds,
  'isLive': video.isLive,
  'source': 'youtube',
};

/// Audio entries left in the video registry by 0.5.0, which saved
/// audio downloads as videos. They are migrated into Downloaded Songs
/// on load. Pure, for unit tests.
List<DownloadedVideo> legacyAudioDownloads(List<DownloadedVideo> entries) =>
    entries.where((v) => v.isAudio).toList();

String encodeDownloadedVideos(List<DownloadedVideo> videos) =>
    jsonEncode(videos.map((v) => v.toJson()).toList());

/// Tolerant registry decode: malformed entries are skipped, never fatal.
List<DownloadedVideo> decodeDownloadedVideos(String raw) {
  if (raw.trim().isEmpty) return const [];
  final decoded = jsonDecode(raw);
  if (decoded is! List) return const [];
  return decoded
      .whereType<Map>()
      .map((e) => DownloadedVideo.fromJson(Map<String, dynamic>.from(e)))
      .where((v) => v.id.isNotEmpty && v.fileName.isNotEmpty)
      .toList();
}

/// Live state of one in-flight video download.
class VideoDownloadState {
  const VideoDownloadState({
    required this.receivedBytes,
    this.totalBytes,
    this.cancelling = false,
  });

  final int receivedBytes;
  final int? totalBytes;
  final bool cancelling;

  double? get progress {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (receivedBytes / total).clamp(0.0, 1.0);
  }
}

/// Search, stream resolution, offline download and the downloaded-videos
/// registry. Music downloads keep using their own pipeline; this service
/// only handles muxed video streams and reuses [writeDownloadAtomically] so
/// a cancelled/failed transfer never leaves a partial file behind.
class VideoDownloadService {
  VideoDownloadService._();

  static final VideoDownloadService instance = VideoDownloadService._();

  final ValueNotifier<List<DownloadedVideo>> downloaded =
      ValueNotifier<List<DownloadedVideo>>(const []);
  final ValueNotifier<Map<String, VideoDownloadState>> activeDownloads =
      ValueNotifier<Map<String, VideoDownloadState>>(const {});

  final Map<String, DownloadCancellation> _cancellations = {};

  /// Per-client resolution failures from the most recent
  /// [playbackCandidates] run, for the player's error detail line.
  List<String> lastPlaybackResolveErrors = const [];
  final Map<String, Future<DownloadedVideo>> _inFlight = {};
  Future<void>? _loadFuture;
  Directory? _videosDir;

  Future<Directory> videosDirectory() async {
    final cached = _videosDir;
    if (cached != null) return cached;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/videos');
    await dir.create(recursive: true);
    _videosDir = dir;
    return dir;
  }

  Future<File> _registryFile() async =>
      File('${(await videosDirectory()).path}/registry.json');

  Future<File> fileFor(DownloadedVideo video) async =>
      File('${(await videosDirectory()).path}/${video.fileName}');

  /// Whether [videoId] is saved offline. Audio downloads are songs
  /// (Downloaded Songs), not videos, so the audio kind checks the
  /// offline song registry; the video kind checks this registry.
  bool isDownloaded(String videoId, {String? kind}) {
    if (kind == DownloadedVideo.kindAudio) {
      return isSongAlreadyOffline(videoId) &&
          hasPlayableOfflineFile(videoId);
    }
    final videoSaved = downloaded.value.any(
      (v) => v.id == videoId && !v.isAudio,
    );
    if (kind == DownloadedVideo.kindVideo) return videoSaved;
    return videoSaved || isDownloaded(videoId, kind: DownloadedVideo.kindAudio);
  }

  /// The offline download for [videoId]. With no [kind], the video
  /// download is preferred over an audio-only one.
  DownloadedVideo? downloadedVideo(String videoId, {String? kind}) {
    DownloadedVideo? audio;
    for (final video in downloaded.value) {
      if (video.id != videoId) continue;
      if (kind != null) {
        if (video.kind == kind) return video;
      } else if (!video.isAudio) {
        return video;
      } else {
        audio ??= video;
      }
    }
    return kind == null ? audio : null;
  }

  /// Loads the registry once, pruning entries whose file is gone.
  Future<void> load() {
    return _loadFuture ??= () async {
      try {
        final file = await _registryFile();
        if (!await file.exists()) return;
        final entries = decodeDownloadedVideos(await file.readAsString());
        final dir = await videosDirectory();
        final present = <DownloadedVideo>[];
        for (final entry in entries) {
          if (await File('${dir.path}/${entry.fileName}').exists()) {
            present.add(entry);
          }
        }
        present.sort((a, b) => b.downloadedAtMs.compareTo(a.downloadedAtMs));
        downloaded.value = present;
        // 0.5.0 saved audio downloads in this registry as "videos".
        // Move them into Downloaded Songs where they belong; entries
        // that cannot be migrated stay put rather than losing the file.
        var migrated = false;
        for (final entry in legacyAudioDownloads(present)) {
          if (await _migrateAudioEntryToSongs(entry)) {
            downloaded.value = downloaded.value
                .where((v) => !(v.id == entry.id && v.isAudio))
                .toList();
            migrated = true;
          }
        }
        if (migrated || present.length != entries.length) {
          await _saveRegistry();
        }
      } catch (error, stackTrace) {
        logger.log(
          'Could not load downloaded videos registry',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }();
  }

  /// Moves one legacy audio download (0.5.0 video-registry entry) into
  /// the offline song system: file copied to the tracks directory and
  /// registered as a song, then the video-registry copy is deleted.
  /// Returns false (keeping the entry and file untouched) on failure.
  Future<bool> _migrateAudioEntryToSongs(DownloadedVideo entry) async {
    if (applicationDirPath.isEmpty) return false;
    try {
      final source = await fileFor(entry);
      if (!await source.exists()) return false;
      final destination = File(FilePaths.getAudioPath(entry.id));
      final alreadySong =
          isSongAlreadyOffline(entry.id) &&
          hasPlayableOfflineFile(entry.id);
      var copied = false;
      if (!alreadySong) {
        await destination.parent.create(recursive: true);
        await source.copy(destination.path);
        copied = true;
        final registered = await registerDownloadedAudioAsSong(
          song: songMapForDownloadedAudio(entry.asVideo),
          audioCodec: 'm4a',
        );
        if (!registered) {
          if (copied && await destination.exists()) {
            await destination.delete();
          }
          logger.log(
            'Could not migrate audio download ${entry.id} to songs; '
            'keeping it in the video registry',
          );
          return false;
        }
      }
      if (await source.exists()) await source.delete();
      logger.log('Migrated audio download ${entry.id} to Downloaded Songs');
      return true;
    } catch (error, stackTrace) {
      logger.log(
        'Audio download migration failed for ${entry.id}',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<void> _saveRegistry() async {
    final file = await _registryFile();
    final temporary = File('${file.path}.part');
    await temporary.writeAsString(
      encodeDownloadedVideos(downloaded.value),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  Future<List<MusynVideo>> searchVideos(String query) async {
    final results = await ytClient.search.search(query);
    return results.map(MusynVideo.fromSearchResult).toList();
  }

  static Map<String, String> headersForClient(YoutubeApiClient client) {
    final clientContext = client.payload['context']?['client'];
    final userAgent = clientContext is Map
        ? clientContext['userAgent']?.toString()
        : null;
    return {
      if (userAgent != null && userAgent.isNotEmpty) 'User-Agent': userAgent,
      for (final entry in client.headers.entries)
        entry.key: entry.value.toString(),
    };
  }

  static List<VideoStreamOption> _optionsFromManifest(StreamManifest manifest) {
    VideoStreamOption option(StreamInfo info, {required bool isHls}) {
      final video = info as VideoStreamInfo;
      return VideoStreamOption(
        url: info.url,
        width: video.videoResolution.width,
        height: video.videoResolution.height,
        container: info.container.name,
        qualityLabel: video.qualityLabel,
        sizeBytes: info.size.totalBytes,
        bitrateKbps: info.bitrate.kiloBitsPerSecond,
        isHls: isHls,
        info: info,
      );
    }

    // Ciphered formats (e.g. TV/MWEB/WEB clients without deciphering)
    // carry empty/hostless URLs; using one throws
    // "Invalid argument(s): No host specified in URI" downstream.
    bool usable(StreamInfo stream) =>
        stream.url.hasScheme && stream.url.host.isNotEmpty;
    return [
      for (final stream in manifest.muxed)
        if (usable(stream)) option(stream, isHls: false),
      for (final stream in manifest.hls.whereType<HlsMuxedStreamInfo>())
        if (usable(stream)) option(stream, isHls: true),
    ];
  }

  /// Resolves the best muxed stream for playback or download. Muxed
  /// streams are the requirement, so video-oriented clients go first (see
  /// [videoPlaybackClients]). Every selected URL is validated with a small
  /// range request before it is returned: some clients (notably
  /// ANDROID_VR) hand out muxed URLs the CDN then rejects with HTTP 403,
  /// and returning one of those just makes the player fail or the
  /// download stall. A client whose manifest, selection or validation
  /// fails is skipped in favour of the next one; if every client fails,
  /// the last error is thrown so the UI can show its error/retry state.
  Future<ResolvedVideoStream> resolveStream(
    String videoId, {
    required bool forDownload,
  }) async {
    if (!forDownload) {
      await for (final candidate in playbackCandidates(videoId)) {
        return candidate;
      }
      throw StateError(
        'No video stream available'
        '${lastPlaybackResolveErrors.isEmpty ? '' : ': ${lastPlaybackResolveErrors.join('; ')}'}',
      );
    }
    return _resolveStreamLegacy(videoId, forDownload: true);
  }

  /// Ordered playback candidates, yielded as each resolves so the
  /// player can start with the first and fall through to the next
  /// when the platform player rejects it (initialize error/timeout)
  /// instead of showing an error immediately. iOS: VISIONOS HLS,
  /// IOS HLS, then the generic client chain. Android: NewPipe,
  /// then the chain. Resolution failures are collected in
  /// [lastPlaybackResolveErrors].
  Stream<ResolvedVideoStream> playbackCandidates(
    String videoId, {
    WebViewStreamExtractor? webViewExtractor,
  }) async* {
    final errors = <String>[];
    lastPlaybackResolveErrors = errors;
    final seenUrls = <String>{};
    var yielded = 0;

    final viaNewPipe = await _resolveViaNewPipe(
      videoId,
      forDownload: false,
    );
    if (viaNewPipe != null && seenUrls.add(viaNewPipe.option.url.toString())) {
      yielded++;
      yield viaNewPipe;
    }

    final isIos = !kIsWeb && Platform.isIOS;
    if (isIos) {
      // HLS-capable clients, best first. Verified from VM 2026-12-12:
      // VISIONOS and IOS return hlsManifestUrl directly; WEB (safari)
      // returns it only with signatureTimestamp + visitor id from the
      // watch page. TVHTML5/MWEB return ciphered formats and no HLS,
      // TVHTML5_SIMPLY_EMBEDDED_PLAYER is unsupported, WEB_CREATOR and
      // MEDIA_CONNECT_FRONTEND require login — none are HLS candidates.
      // IOS is tried with and without visitorData: on-device it
      // returned playability OK but no manifest with visitorData.
      final hlsAttempts = <Future<ResolvedVideoStream?> Function()>[
        () => _resolveHlsClient(videoId, YoutubeApiClient.visionOs, errors),
        () => _resolveHlsClient(
              videoId,
              YoutubeApiClient.safari,
              errors,
              withWatchPageTokens: true,
            ),
        () => _resolveHlsClient(
              videoId,
              YoutubeApiClient.ios,
              errors,
              withVisitorData: true,
            ),
        () => _resolveHlsClient(
              videoId,
              YoutubeApiClient.ios,
              errors,
              label: 'IOS(noVD)',
            ),
      ];
      for (final attempt in hlsAttempts) {
        final viaHls = await attempt();
        if (viaHls != null && seenUrls.add(viaHls.option.url.toString())) {
          yielded++;
          yield viaHls;
        }
      }
      // InnerTube on this IP/session may return SABR-only responses
      // (playability OK, no hlsManifestUrl, no direct formats) even
      // though the same requests work elsewhere. A real browser
      // session (WKWebView, offscreen, extraction only — never shown,
      // never plays, so no ads and no embedded player) carries the
      // cookies/BotGuard session YouTube expects and its
      // ytInitialPlayerResponse usually contains an HLS manifest
      // under an iPhone Safari identity.
      if (webViewExtractor != null) {
        final viaWebView = await _resolveViaWebView(
          videoId,
          webViewExtractor,
          errors,
        );
        if (viaWebView != null &&
            seenUrls.add(viaWebView.option.url.toString())) {
          yielded++;
          yield viaWebView;
        }
      }
    }

    for (final client in videoPlaybackClients(ios: isIos)) {
      if (yielded >= 5) break;
      final clientName =
          client.payload['context']?['client']?['clientName']?.toString() ??
          'unknown';
      try {
        final manifest = await ytClient.videos.streams
            .getManifest(videoId, ytClients: [client])
            .timeout(const Duration(seconds: 15));
        final selected = selectBestVideoStream(
          _optionsFromManifest(manifest),
          forDownload: false,
          preferHls: isIos,
        );
        if (selected == null) {
          errors.add('$clientName: no stream');
          continue;
        }
        final headers = headersForClient(client);
        final status = await _validateStreamUrl(selected, headers);
        if (status != null) {
          errors.add('$clientName: HTTP $status');
          continue;
        }
        if (!seenUrls.add(selected.url.toString())) continue;
        yielded++;
        yield ResolvedVideoStream(
          option: selected,
          headers: headers,
          client: client,
          sourceLabel: streamSourceLabel(clientName, selected),
        );
      } catch (error) {
        // youtube_explode_dart HEADs the first stream URL inside
        // getManifest; ciphered/SABR formats have empty URLs, so it
        // throws "No host specified in URI" before our hostless
        // guard in _optionsFromManifest ever runs. Report it as
        // no-stream and continue the chain.
        errors.add(
          error.toString().contains('No host specified')
              ? '$clientName: no stream (ciphered)'
              : '$clientName: $error',
        );
        logger.log('Video manifest via $clientName failed for $videoId: '
            '$error');
      }
    }
  }

  Future<ResolvedVideoStream> _resolveStreamLegacy(
    String videoId, {
    required bool forDownload,
  }) async {
    // NewPipeExtractor first: it is the extraction method NewPipe/YMusic
    // style apps use, and its muxed stream URLs are served on-device
    // where direct InnerTube muxed URLs get rejected. The InnerTube
    // client chain below remains as a fallback.
    final viaNewPipe = await _resolveViaNewPipe(
      videoId,
      forDownload: forDownload,
    );
    if (viaNewPipe != null) return viaNewPipe;
    final isIos = !kIsWeb && Platform.isIOS;
    Object? lastError;
    final clients = videoPlaybackClients(ios: isIos);
    for (final client in clients) {
      final clientName =
          client.payload['context']?['client']?['clientName']?.toString() ??
          'unknown';
      try {
        final manifest = await ytClient.videos.streams
            .getManifest(videoId, ytClients: [client])
            .timeout(Duration(seconds: forDownload ? 12 : 30));
        final selected = selectBestVideoStream(
          _optionsFromManifest(manifest),
          forDownload: forDownload,
          preferHls: isIos && !forDownload,
        );
        if (selected == null) {
          lastError = StateError(
            'No muxed video stream available from $clientName',
          );
          logger.log('Video manifest via $clientName for $videoId: '
              'no muxed stream');
          continue;
        }
        final headers = headersForClient(client);
        // Downloads skip the validation probe: googlevideo URLs can be
        // single-use for some clients, and a probe range GET may burn
        // the URL before the real download starts. The chunked
        // downloader surfaces a dead URL as a clear error instead.
        final status = forDownload
            ? null
            : await _validateStreamUrl(selected, headers);
        if (status != null) {
          lastError = StateError(
            'Video stream from $clientName rejected (HTTP $status)',
          );
          logger.log('Video stream via $clientName for $videoId '
              'failed validation: HTTP $status');
          continue;
        }
        logger.log('Video stream via $clientName for $videoId: '
            '${selected.qualityLabel} ${selected.container}'
            '${selected.isHls ? ' HLS' : ''}');
        return ResolvedVideoStream(
          option: selected,
          headers: headers,
          client: client,
          sourceLabel: streamSourceLabel(clientName, selected),
        );
      } catch (error) {
        lastError = error;
        logger.log('Video manifest via $clientName failed for $videoId: '
            '$error');
      }
    }
    throw lastError ?? StateError('No video stream available');
  }

  /// Headers sent with NewPipeExtractor stream URLs, for validation,
  /// playback and download alike. The URLs are not bound to an InnerTube
  /// client identity, so a plain browser user-agent is enough.
  static const Map<String, String> _newPipeHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
  };

  /// Validates a WebView-extracted stream and wraps it as a
  /// candidate. HLS preferred; direct muxed as fallback.
  Future<ResolvedVideoStream?> _resolveViaWebView(
    String videoId,
    WebViewStreamExtractor extractor,
    List<String> errors,
  ) async {
    try {
      final extraction = await extractor(videoId, errors)
          .timeout(const Duration(seconds: 20));
      if (extraction == null || !extraction.hasStream) {
        errors.add(
          'WEBVIEW HLS: no stream'
          '${extraction == null || extraction.detail.isEmpty ? '' : ' (${extraction.detail})'}',
        );
        return null;
      }
      final isHls = extraction.hlsUrl != null;
      final option = VideoStreamOption(
        url: extraction.hlsUrl ?? extraction.muxedUrl!,
        width: extraction.height * 16 ~/ 9,
        height: extraction.height,
        container: isHls ? 'm3u8' : extraction.container,
        qualityLabel: isHls
            ? 'HLS'
            : (extraction.height > 0 ? '${extraction.height}p' : ''),
        sizeBytes: 0,
        bitrateKbps: 0,
        isHls: isHls,
      );
      final status = await _validateStreamUrl(option, const {});
      if (status != null) {
        errors.add('WEBVIEW ${isHls ? 'HLS' : 'MP4'}: HTTP $status');
        return null;
      }
      logger.log(
        'Video stream via WEBVIEW ${isHls ? 'HLS' : 'muxed'} for $videoId',
      );
      return ResolvedVideoStream(
        option: option,
        headers: const {},
        sourceLabel: isHls ? 'WEBVIEW HLS' : 'WEBVIEW MP4',
      );
    } catch (error) {
      errors.add('WEBVIEW HLS: $error');
      logger.log('WebView extraction failed for $videoId: $error');
      return null;
    }
  }

  /// iOS playback resolution: asks the Apple InnerTube clients
  /// (VISIONOS, then IOS) directly for their HLS master manifest and
  /// hands that URL to AVPlayer, which handles adaptive quality and
  /// the separate audio rendition itself. The manifest and its
  /// segments are served without client-bound headers, so no
  /// httpHeaders are passed to the player. Returns null on any
  /// failure so [resolveStream] can fall back to the generic chain.
  Future<ResolvedVideoStream?> _resolveHlsClient(
    String videoId,
    YoutubeApiClient client,
    List<String> errors, {
    bool withVisitorData = false,
    bool withWatchPageTokens = false,
    String? label,
  }) async {
    final clientName = label ??
        client.payload['context']?['client']?['clientName']?.toString() ??
        'unknown';
    try {
      final clientContext = client.payload['context']?['client'];
      // Match youtube_explode_dart's own player request construction
      // (VideoController.getPlayerResponse): string client name in
      // X-Youtube-Client-Name, Sec-Fetch-Mode, and visitorData in the
      // context for the IOS client.
      final payload = Map<String, dynamic>.from(client.payload);
      if (withVisitorData) {
        final visitorData = await _extractVisitorData(client);
        if (visitorData != null) {
          final context = Map<String, dynamic>.from(
            payload['context'] as Map,
          );
          final clientMap = Map<String, dynamic>.from(
            context['client'] as Map,
          );
          clientMap['visitorData'] = visitorData;
          context['client'] = clientMap;
          payload['context'] = context;
        }
      }
      final requestHeaders = <String, String>{
        ...headersForClient(client),
        'Content-Type': 'application/json',
        'Origin': 'https://www.youtube.com',
        'Sec-Fetch-Mode': 'navigate',
      };
      if (clientContext is Map) {
        final name = clientContext['clientName'];
        if (name != null) {
          requestHeaders['X-Youtube-Client-Name'] = name.toString();
        }
        final version = clientContext['clientVersion'];
        if (version != null) {
          requestHeaders['X-Youtube-Client-Version'] = version.toString();
        }
      }
      final body = <String, dynamic>{
        ...payload,
        'videoId': videoId,
        'contentCheckOk': true,
        'racyCheckOk': true,
      };
      if (withWatchPageTokens) {
        // WEB/TV-family clients answer UNPLAYABLE ("page needs to be
        // reloaded") without signatureTimestamp; with it, WEB returns
        // an HLS manifest. Tokens come from the watch page ytCfg,
        // same as youtube_explode_dart's getPlayerResponse.
        final tokens = await _fetchWatchPageTokens(videoId);
        if (tokens.sts != null) {
          body['playbackContext'] = {
            'contentPlaybackContext': {
              'html5Preference': 'HTML5_PREF_WANTS',
              'signatureTimestamp': tokens.sts,
            },
          };
        }
        if (tokens.visitorData != null) {
          requestHeaders['X-Goog-Visitor-Id'] = tokens.visitorData!;
        }
      }
      final response = await http
          .post(
            Uri.parse(client.apiUrl),
            headers: requestHeaders,
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        errors.add('$clientName HLS: player HTTP ${response.statusCode}');
        logger.log('iOS HLS via $clientName for $videoId: '
            'player HTTP ${response.statusCode}');
        return null;
      }
      final decoded = jsonDecode(response.body);
      final manifestUrl = decoded is Map<String, dynamic>
          ? extractHlsManifestUrl(decoded)
          : null;
      if (manifestUrl == null) {
        // Explicit extraction: the one-liner ternary with a
        // null-aware index in the then-branch
        // (`decoded is Map ? (x as Map?)?['status'] : null`) is a
        // parse ambiguity in Dart and fails compilation.
        Object? status;
        if (decoded is Map) {
          final playability = decoded['playabilityStatus'];
          if (playability is Map) {
            status = playability['status'];
          }
        }
        final keys = decoded is Map
            ? streamingDataKeysSummary(decoded)
            : 'keys: none';
        errors.add('$clientName HLS: no manifest'
            '${status == null ? '' : ' ($status)'} $keys');
        logger.log('iOS HLS via $clientName for $videoId: '
            'no HLS manifest in player response ($status)');
        return null;
      }
      final option = VideoStreamOption(
        url: manifestUrl,
        width: 0,
        height: 0,
        container: 'm3u8',
        qualityLabel: 'HLS',
        sizeBytes: 0,
        bitrateKbps: 0,
        isHls: true,
      );
      final status = await _validateStreamUrl(
        option,
        headersForClient(client),
      );
      if (status != null) {
        errors.add('$clientName HLS: manifest HTTP $status');
        logger.log('iOS HLS via $clientName for $videoId '
            'failed validation: HTTP $status');
        return null;
      }
      logger.log('Video stream via $clientName HLS master for $videoId');
      return ResolvedVideoStream(
        option: option,
        headers: const {},
        client: client,
        sourceLabel: '$clientName HLS',
      );
    } catch (error) {
      errors.add('$clientName HLS: $error');
      logger.log('iOS HLS via $clientName failed for $videoId: $error');
      return null;
    }
  }

  String? _visitorData;

  /// Same visitorData extraction youtube_explode_dart performs for
  /// the IOS client. Best-effort: null on any failure.
  Future<String?> _extractVisitorData(YoutubeApiClient client) async {
    if (_visitorData != null) return _visitorData;
    try {
      final userAgent =
          client.payload['context']?['client']?['userAgent']?.toString();
      final response = await http
          .get(
            Uri.parse('https://www.youtube.com/sw.js_data'),
            headers: {
              if (userAgent != null) 'User-Agent': userAgent,
              'Content-Type': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 10));
      var body = response.body;
      if (body.startsWith(")]}'")) body = body.substring(4);
      final data = jsonDecode(body) as List<dynamic>;
      final value = data[0][2][0][0][13]?.toString();
      return _visitorData = value;
    } catch (error) {
      logger.log('visitorData extraction failed: $error');
      return null;
    }
  }

  ({String? sts, String? visitorData})? _watchPageTokens;

  /// signatureTimestamp + visitorData from the watch page ytCfg,
  /// cached per session. Best-effort: nulls on any failure.
  Future<({String? sts, String? visitorData})> _fetchWatchPageTokens(
    String videoId,
  ) async {
    final cached = _watchPageTokens;
    if (cached != null) return cached;
    try {
      final response = await http
          .get(
            Uri.parse('https://www.youtube.com/watch?v=$videoId'),
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
                      'AppleWebKit/605.1.15 (KHTML, like Gecko) '
                      'Version/15.5 Safari/605.1.15',
              'Accept-Language': 'en-US',
            },
          )
          .timeout(const Duration(seconds: 15));
      final tokens = parseWatchPageTokens(response.body);
      return _watchPageTokens = tokens;
    } catch (error) {
      logger.log('Watch page token fetch failed: $error');
      return (sts: null, visitorData: null);
    }
  }

  /// Resolves a muxed stream through NewPipeExtractor (Android only).
  /// Returns null on any failure so [resolveStream] can fall back to the
  /// InnerTube client chain.
  Future<ResolvedVideoStream?> _resolveViaNewPipe(
    String videoId, {
    required bool forDownload,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final video = await VideoExtractor.getStream(
        'https://www.youtube.com/watch?v=$videoId',
      ).timeout(const Duration(seconds: 30));
      final options = <VideoStreamOption>[];
      for (final stream in video.videoStreams) {
        final rawUrl = stream.url;
        if (rawUrl == null || rawUrl.isEmpty) continue;
        final url = Uri.tryParse(rawUrl);
        if (url == null || !url.hasScheme) continue;
        final height = parseVideoResolutionHeight(stream.resolution);
        options.add(
          VideoStreamOption(
            url: url,
            width: height * 16 ~/ 9,
            height: height,
            container: normalizeVideoContainer(
              stream.formatSuffix,
              stream.formatName,
            ),
            qualityLabel: stream.resolution ?? '',
            sizeBytes: 0,
            bitrateKbps: 0,
          ),
        );
      }
      if (options.isEmpty && !forDownload) {
        final hlsUrl = video.videoInfo.hlsUrl;
        final url = hlsUrl == null ? null : Uri.tryParse(hlsUrl);
        if (url != null && url.hasScheme) {
          options.add(
            VideoStreamOption(
              url: url,
              width: 0,
              height: 0,
              container: 'm3u8',
              qualityLabel: 'HLS',
              sizeBytes: 0,
              bitrateKbps: 0,
              isHls: true,
            ),
          );
        }
      }
      final selected = selectBestVideoStream(
        options,
        forDownload: forDownload,
      );
      if (selected == null) {
        logger.log('NewPipeExtractor for $videoId: no muxed stream');
        return null;
      }
      // See resolveStream: no validation probe for downloads.
      final status = forDownload
          ? null
          : await _validateStreamUrl(selected, _newPipeHeaders);
      if (status != null) {
        logger.log('NewPipeExtractor stream for $videoId '
            'failed validation: HTTP $status');
        return null;
      }
      logger.log('Video stream via NewPipeExtractor for $videoId: '
          '${selected.qualityLabel} ${selected.container}'
          '${selected.isHls ? ' HLS' : ''}');
      return ResolvedVideoStream(
        option: selected,
        headers: _newPipeHeaders,
        sourceLabel: streamSourceLabel('NewPipe', selected),
      );
    } catch (error) {
      logger.log('NewPipeExtractor failed for $videoId: $error');
      return null;
    }
  }

  /// Chunked ranged HTTP download, the way yt-dlp/NewPipe fetch
  /// googlevideo streams: sequential ~8 MB `Range` requests instead of
  /// one full GET (which the CDN throttles and sometimes rejects), each
  /// chunk retried up to 3 times resuming from the byte offset already
  /// received. [onTotal] reports the file size as soon as the first
  /// response reveals it (Content-Range/Content-Length) so progress can
  /// show a percentage. Works for NewPipeExtractor and InnerTube URLs
  /// alike, as long as [headers] are the ones the URL is bound to.
  Stream<List<int>> _chunkedDownloadBytes(
    Uri url,
    Map<String, String> headers, {
    void Function(int totalBytes)? onTotal,
  }) async* {
    final client = http.Client();
    var offset = 0;
    int? total;
    try {
      while (true) {
        final range = planDownloadChunk(offset, totalBytes: total);
        if (range == null) break;
        var attempts = 0;
        while (true) {
          attempts++;
          final chunkStart = offset;
          try {
            final request = http.Request('GET', url)
              ..headers.addAll(headers)
              ..headers['Range'] = 'bytes=${range.start}-${range.end}';
            final response = await client
                .send(request)
                .timeout(const Duration(seconds: 30));
            if (response.statusCode == 200) {
              if (offset > 0) {
                // Server ignored the range; using this body would
                // duplicate bytes. Treat as a failed chunk.
                await response.stream.listen((_) {}).cancel();
                throw HttpException(
                  'Download server ignored range request',
                  uri: url,
                );
              }
              final length = response.contentLength;
              if (length != null && length > 0) {
                total = length;
                onTotal?.call(length);
              }
              await for (final chunk in response.stream) {
                offset += chunk.length;
                yield chunk;
              }
              return;
            }
            if (response.statusCode != 206) {
              await response.stream.listen((_) {}).cancel();
              throw HttpException(
                'Download rejected (HTTP ${response.statusCode})',
                uri: url,
              );
            }
            final rangeTotal = parseContentRangeTotal(
              response.headers['content-range'],
            );
            if (rangeTotal != null && rangeTotal > 0 && total == null) {
              total = rangeTotal;
              onTotal?.call(rangeTotal);
            }
            await for (final chunk in response.stream) {
              offset += chunk.length;
              yield chunk;
            }
            break;
          } catch (error) {
            if (error is DownloadCancelled) rethrow;
            // Bytes already yielded for this chunk stay yielded; the
            // retry resumes from the current offset. Re-plan the range
            // unless nothing was received and attempts are exhausted.
            if (attempts >= 3) rethrow;
            logger.log(
              'Download chunk at $chunkStart failed '
              '(attempt $attempts), retrying: $error',
            );
            await Future<void>.delayed(Duration(seconds: attempts * 2));
            if (offset != chunkStart) break;
          }
        }
        if (total == null) {
          // No size known and the last chunk came back short of a full
          // chunk: that was the end of the file.
          if (offset - range.start < 8 * 1024 * 1024) break;
        }
      }
    } finally {
      client.close();
    }
  }

  /// Probes [option]'s URL with the headers it is bound to. Returns null
  /// when the CDN serves it (HTTP 200/206 for a direct stream, 200 for an
  /// HLS manifest), otherwise the HTTP status code. Throws on network
  /// errors/timeouts, which the caller treats like a failed validation.
  /// The body is never collected: the response stream is cancelled as
  /// soon as the status is known.
  static Future<int?> _validateStreamUrl(
    VideoStreamOption option,
    Map<String, String> headers,
  ) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', option.url)
        ..headers.addAll(headers);
      if (!option.isHls) {
        request.headers['Range'] = 'bytes=0-1023';
      }
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 8));
      final status = response.statusCode;
      await response.stream.listen((_) {}).cancel();
      final ok = option.isHls
          ? status == 200
          : (status == 200 || status == 206);
      return ok ? null : status;
    } finally {
      client.close();
    }
  }

  /// Download choices for the options sheet: every muxed video quality
  /// plus the best audio-only streams (M4A preferred), via
  /// NewPipeExtractor when available, else the InnerTube chain. URLs
  /// are deliberately NOT validation-probed (a probe can burn a
  /// single-use googlevideo URL); the chunked downloader reports a
  /// dead URL as a clear error and [download] falls through to the
  /// next option of the same kind.
  Future<List<VideoDownloadOption>> downloadOptions(MusynVideo video) async {
    final viaNewPipe = await _newPipeDownloadOptions(video.id);
    if (viaNewPipe.isNotEmpty) return sortDownloadOptions(viaNewPipe);
    return sortDownloadOptions(await _innerTubeDownloadOptions(video.id));
  }

  Future<List<VideoDownloadOption>> _newPipeDownloadOptions(
    String videoId,
  ) async {
    if (kIsWeb || !Platform.isAndroid) return const [];
    try {
      final video = await VideoExtractor.getStream(
        'https://www.youtube.com/watch?v=$videoId',
      ).timeout(const Duration(seconds: 30));
      final options = <VideoDownloadOption>[];
      final seenVideo = <String>{};
      for (final stream in video.videoStreams) {
        final rawUrl = stream.url;
        if (rawUrl == null || rawUrl.isEmpty) continue;
        final url = Uri.tryParse(rawUrl);
        if (url == null || !url.hasScheme) continue;
        final height = parseVideoResolutionHeight(stream.resolution);
        final container = normalizeVideoContainer(
          stream.formatSuffix,
          stream.formatName,
        );
        if (!seenVideo.add('$height/$container')) continue;
        final quality = (stream.resolution ?? '').isNotEmpty
            ? stream.resolution!
            : (height > 0 ? '${height}p' : '');
        options.add(
          VideoDownloadOption(
            kind: DownloadedVideo.kindVideo,
            label:
                'Video${quality.isEmpty ? '' : ' · $quality'} '
                '${container.toUpperCase()}',
            resolved: ResolvedVideoStream(
              option: VideoStreamOption(
                url: url,
                width: height * 16 ~/ 9,
                height: height,
                container: container,
                qualityLabel: quality,
                sizeBytes: 0,
                bitrateKbps: 0,
              ),
              headers: _newPipeHeaders,
            ),
          ),
        );
      }
      final seenAudio = <String>{};
      for (final stream in video.audioOnlyStreams) {
        final rawUrl = stream.url;
        if (rawUrl == null || rawUrl.isEmpty) continue;
        final url = Uri.tryParse(rawUrl);
        if (url == null || !url.hasScheme) continue;
        final container = normalizeAudioContainer(
          stream.formatSuffix,
          stream.formatName,
        );
        // Keep the best bitrate per container; options are sorted later
        // and the sheet shows the top audio choices.
        final key = container;
        final existing = options.indexWhere(
          (o) => o.isAudio && o.resolved.option.container == key,
        );
        final candidate = VideoDownloadOption(
          kind: DownloadedVideo.kindAudio,
          label:
              'Audio · ${container.toUpperCase()}'
              '${stream.averageBitrate > 0 ? ' ${stream.averageBitrate} kbps' : ''}',
          resolved: ResolvedVideoStream(
            option: VideoStreamOption(
              url: url,
              width: 0,
              height: 0,
              container: container,
              qualityLabel:
                  'Audio · ${container.toUpperCase()}'
                  '${stream.averageBitrate > 0 ? ' ${stream.averageBitrate} kbps' : ''}',
              sizeBytes: 0,
              bitrateKbps: stream.averageBitrate.toDouble(),
            ),
            headers: _newPipeHeaders,
          ),
        );
        if (!seenAudio.add(key)) {
          if (existing >= 0 &&
              candidate.resolved.option.bitrateKbps >
                  options[existing].resolved.option.bitrateKbps) {
            options[existing] = candidate;
          }
          continue;
        }
        options.add(candidate);
      }
      return options;
    } catch (error) {
      logger.log('NewPipeExtractor options failed for $videoId: $error');
      return const [];
    }
  }

  Future<List<VideoDownloadOption>> _innerTubeDownloadOptions(
    String videoId,
  ) async {
    final isIos = !kIsWeb && Platform.isIOS;
    Object? lastError;
    // On iOS no single client offers everything downloadable: the
    // Apple clients have direct M4A audio but no muxed video, the
    // ANDROID client has muxed video. Accumulate across clients
    // (deduped) until both kinds are covered. Elsewhere the first
    // client with options wins, as before.
    final accumulated = <VideoDownloadOption>[];
    final seen = <String>{};
    for (final client in videoPlaybackClients(ios: isIos)) {
      try {
        final manifest = await ytClient.videos.streams
            .getManifest(videoId, ytClients: [client])
            .timeout(const Duration(seconds: 15));
        final headers = headersForClient(client);
        final options = <VideoDownloadOption>[];
        for (final option in _optionsFromManifest(manifest)) {
          if (option.isHls) continue;
          options.add(
            VideoDownloadOption(
              kind: DownloadedVideo.kindVideo,
              label:
                  'Video · ${option.qualityLabel} '
                  '${option.container.toUpperCase()}',
              resolved: ResolvedVideoStream(
                option: option,
                headers: headers,
                client: client,
              ),
            ),
          );
        }
        for (final stream in manifest.audioOnly) {
          if (!stream.url.hasScheme || stream.url.host.isEmpty) continue;
          final container = normalizeAudioContainer(
            stream.container.name,
            null,
          );
          if (isIos && container != 'm4a') continue;
          options.add(
            VideoDownloadOption(
              kind: DownloadedVideo.kindAudio,
              label:
                  'Audio · ${container.toUpperCase()} '
                  '${stream.bitrate.kiloBitsPerSecond.round()} kbps',
              resolved: ResolvedVideoStream(
                option: VideoStreamOption(
                  url: stream.url,
                  width: 0,
                  height: 0,
                  container: container,
                  qualityLabel:
                      'Audio · ${container.toUpperCase()} '
                      '${stream.bitrate.kiloBitsPerSecond.round()} kbps',
                  sizeBytes: stream.size.totalBytes,
                  bitrateKbps: stream.bitrate.kiloBitsPerSecond,
                  info: stream,
                ),
                headers: headers,
                client: client,
              ),
            ),
          );
        }
        if (!isIos) {
          if (options.isNotEmpty) return options;
          continue;
        }
        for (final option in options) {
          final o = option.resolved.option;
          final key = option.isAudio
              ? 'audio/${o.container}/${o.bitrateKbps.round()}'
              : 'video/${o.container}/${o.height}';
          if (seen.add(key)) accumulated.add(option);
        }
        final hasVideo = accumulated.any((o) => !o.isAudio);
        final hasAudio = accumulated.any((o) => o.isAudio);
        if (hasVideo && hasAudio) return accumulated;
      } catch (error) {
        lastError = error;
        logger.log('Download options via '
            '${client.payload['context']?['client']?['clientName']} '
            'failed for $videoId: $error');
      }
    }
    if (accumulated.isNotEmpty) return accumulated;
    throw lastError ?? StateError('No downloadable stream available');
  }

  /// Downloads [video] for offline playback, as [option] when given
  /// (from the options sheet), otherwise the best video quality. Safe
  /// to call twice for the same kind: an already-downloaded entry
  /// returns immediately and a duplicate call joins the in-flight
  /// download. Video and audio downloads of the same video are
  /// separate entries and can coexist.
  Future<DownloadedVideo> download(
    MusynVideo video, {
    VideoDownloadOption? option,
  }) async {
    await load();
    final kind = option?.kind ?? DownloadedVideo.kindVideo;
    if (kind == DownloadedVideo.kindAudio &&
        isDownloaded(video.id, kind: kind)) {
      // Already in Downloaded Songs; never create a duplicate.
      return _songDownloadEntry(video);
    }
    final existing = downloadedVideo(video.id, kind: kind);
    if (existing != null && await (await fileFor(existing)).exists()) {
      return existing;
    }
    final key = '${video.id}/$kind';
    final running = _inFlight[key];
    if (running != null) return running;
    final future = _download(video, option: option);
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<DownloadedVideo> _download(
    MusynVideo video, {
    VideoDownloadOption? option,
  }) async {
    final cancellation = DownloadCancellation();
    _cancellations[video.id] = cancellation;
    _setState(video.id, const VideoDownloadState(receivedBytes: 0));
    try {
      final options = await cancellation.race(downloadOptions(video));
      final kind = option?.kind ?? DownloadedVideo.kindVideo;
      // Try the chosen option first, then the other options of the
      // same kind: a dead/403 URL should not fail the whole download
      // when another quality or container would work.
      final attempts = <VideoDownloadOption>[
        if (option != null) option,
        ...options.where(
          (o) => o.kind == kind && o.resolved.option.url != option?.resolved.option.url,
        ),
      ];
      if (attempts.isEmpty) {
        throw StateError('No downloadable ${kind} stream available');
      }
      Object? lastError;
      for (final attempt in attempts) {
        cancellation.check();
        try {
          return await _downloadOption(video, attempt, cancellation);
        } on DownloadCancelled {
          rethrow;
        } catch (error) {
          lastError = error;
          logger.log(
            'Download of ${video.id} via ${attempt.label} failed: $error',
          );
          _setState(video.id, const VideoDownloadState(receivedBytes: 0));
        }
      }
      throw lastError ?? StateError('Download failed');
    } finally {
      _cancellations.remove(video.id);
      _setState(video.id, null);
    }
  }

  /// Entry describing an audio download that lives in Downloaded
  /// Songs (not this registry), for callers expecting a result.
  DownloadedVideo _songDownloadEntry(MusynVideo video) {
    final file = File(FilePaths.getAudioPath(video.id));
    return DownloadedVideo(
      id: video.id,
      title: video.title,
      author: video.author,
      thumbnailUrl: video.thumbnailUrl,
      fileName: file.path.split('/').last,
      sizeBytes: file.existsSync() ? file.lengthSync() : 0,
      downloadedAtMs: DateTime.now().millisecondsSinceEpoch,
      durationSeconds: video.durationSeconds,
      qualityLabel: 'Audio · M4A',
      kind: DownloadedVideo.kindAudio,
    );
  }

  Future<DownloadedVideo> _downloadOption(
    MusynVideo video,
    VideoDownloadOption choice,
    DownloadCancellation cancellation,
  ) async {
    final option = choice.resolved.option;
    // Audio downloads are songs: same tracks directory and registry
    // as music downloads, so they land in Downloaded Songs. Video
    // downloads stay in the videos directory/registry.
    final File destination;
    final String fileName;
    if (choice.isAudio) {
      if (applicationDirPath.isEmpty) {
        throw StateError('Song download directory unavailable');
      }
      destination = File(FilePaths.getAudioPath(video.id));
      fileName = destination.path.split('/').last;
      await destination.parent.create(recursive: true);
    } else {
      final dir = await videosDirectory();
      fileName = sanitizeVideoFileName(
        video.title,
        video.id,
        option.container,
      );
      destination = File('${dir.path}/$fileName');
    }
    int? knownTotal = option.sizeBytes > 0 ? option.sizeBytes : null;
    await writeDownloadAtomically(
      destination: destination,
      bytes: _chunkedDownloadBytes(
        option.url,
        choice.resolved.headers,
        onTotal: (total) => knownTotal = total,
      ),
      cancellation: cancellation,
      expectedBytes: option.sizeBytes > 0 ? option.sizeBytes : null,
      totalBytes: () => knownTotal,
      minimumBytes: choice.isAudio ? minimumOfflineAudioBytes : 65536,
      idleTimeout: const Duration(seconds: 60),
      onProgress: (received, total) => _setState(
        video.id,
        VideoDownloadState(receivedBytes: received, totalBytes: total),
      ),
    );
    if (choice.isAudio) {
      final registered = await registerDownloadedAudioAsSong(
        song: songMapForDownloadedAudio(video),
        audioBitrateKbps: option.bitrateKbps > 0
            ? option.bitrateKbps.round()
            : null,
        audioCodec: option.container,
      );
      if (!registered) {
        // Do not leave an unregistered file claiming to be a
        // downloaded song.
        if (await destination.exists()) await destination.delete();
        throw StateError('Could not save audio to Downloaded Songs');
      }
      return _songDownloadEntry(video);
    }
    final entry = DownloadedVideo(
      id: video.id,
      title: video.title,
      author: video.author,
      thumbnailUrl: video.thumbnailUrl,
      fileName: fileName,
      sizeBytes: await destination.length(),
      downloadedAtMs: DateTime.now().millisecondsSinceEpoch,
      durationSeconds: video.durationSeconds,
      qualityLabel: option.qualityLabel,
      kind: choice.kind,
    );
    downloaded.value = [
      entry,
      ...downloaded.value.where(
        (v) => !(v.id == video.id && v.kind == choice.kind),
      ),
    ];
    await _saveRegistry();
    return entry;
  }

  void cancelDownload(String videoId) {
    final state = activeDownloads.value[videoId];
    if (state != null) {
      _setState(
        videoId,
        VideoDownloadState(
          receivedBytes: state.receivedBytes,
          totalBytes: state.totalBytes,
          cancelling: true,
        ),
      );
    }
    _cancellations[videoId]?.cancel();
  }

  Future<void> deleteDownloaded(DownloadedVideo video) async {
    await load();
    final file = await fileFor(video);
    if (await file.exists()) await file.delete();
    downloaded.value = downloaded.value
        .where((v) => !(v.id == video.id && v.kind == video.kind))
        .toList();
    await _saveRegistry();
  }

  void _setState(String videoId, VideoDownloadState? state) {
    final next = Map<String, VideoDownloadState>.from(activeDownloads.value);
    if (state == null) {
      next.remove(videoId);
    } else {
      next[videoId] = state;
    }
    activeDownloads.value = next;
  }
}
