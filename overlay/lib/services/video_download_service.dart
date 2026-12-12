import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:newpipeextractor_dart/newpipeextractor_dart.dart';
import 'package:musyn/constants/clients.dart';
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
  });

  final VideoStreamOption option;
  final Map<String, String> headers;

  /// InnerTube client that minted [option]'s URL, when resolved through
  /// youtube_explode_dart. Null for NewPipeExtractor streams, which are
  /// fetched over plain HTTP instead.
  final YoutubeApiClient? client;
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
}) {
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
List<YoutubeApiClient> videoPlaybackClients() {
  final clients = <YoutubeApiClient>[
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
  });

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
  };
}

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

  bool isDownloaded(String videoId) =>
      downloaded.value.any((v) => v.id == videoId);

  DownloadedVideo? downloadedVideo(String videoId) {
    for (final video in downloaded.value) {
      if (video.id == videoId) return video;
    }
    return null;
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
        if (present.length != entries.length) await _saveRegistry();
      } catch (error, stackTrace) {
        logger.log(
          'Could not load downloaded videos registry',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }();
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

    return [
      for (final stream in manifest.muxed) option(stream, isHls: false),
      for (final stream in manifest.hls.whereType<HlsMuxedStreamInfo>())
        option(stream, isHls: true),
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
    // NewPipeExtractor first: it is the extraction method NewPipe/YMusic
    // style apps use, and its muxed stream URLs are served on-device
    // where direct InnerTube muxed URLs get rejected. The InnerTube
    // client chain below remains as a fallback.
    final viaNewPipe = await _resolveViaNewPipe(
      videoId,
      forDownload: forDownload,
    );
    if (viaNewPipe != null) return viaNewPipe;
    Object? lastError;
    final clients = videoPlaybackClients();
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
        final status = await _validateStreamUrl(selected, headers);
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
      final status = await _validateStreamUrl(selected, _newPipeHeaders);
      if (status != null) {
        logger.log('NewPipeExtractor stream for $videoId '
            'failed validation: HTTP $status');
        return null;
      }
      logger.log('Video stream via NewPipeExtractor for $videoId: '
          '${selected.qualityLabel} ${selected.container}'
          '${selected.isHls ? ' HLS' : ''}');
      return ResolvedVideoStream(option: selected, headers: _newPipeHeaders);
    } catch (error) {
      logger.log('NewPipeExtractor failed for $videoId: $error');
      return null;
    }
  }

  /// Plain HTTP byte stream for downloading a NewPipeExtractor stream,
  /// which has no youtube_explode_dart [StreamInfo] to fetch through.
  Stream<List<int>> _httpDownloadBytes(
    Uri url,
    Map<String, String> headers,
  ) async* {
    final client = http.Client();
    try {
      final request = http.Request('GET', url)..headers.addAll(headers);
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200 && response.statusCode != 206) {
        await response.stream.listen((_) {}).cancel();
        throw HttpException(
          'Video download rejected (HTTP ${response.statusCode})',
          uri: url,
        );
      }
      yield* response.stream;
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

  /// Downloads [video] for offline playback. Safe to call twice: an
  /// already-downloaded video returns immediately and a duplicate call
  /// joins the in-flight download.
  Future<DownloadedVideo> download(MusynVideo video) async {
    await load();
    final existing = downloadedVideo(video.id);
    if (existing != null && await (await fileFor(existing)).exists()) {
      return existing;
    }
    final running = _inFlight[video.id];
    if (running != null) return running;
    final future = _download(video);
    _inFlight[video.id] = future;
    try {
      return await future;
    } finally {
      _inFlight.remove(video.id);
    }
  }

  Future<DownloadedVideo> _download(MusynVideo video) async {
    final cancellation = DownloadCancellation();
    _cancellations[video.id] = cancellation;
    _setState(video.id, const VideoDownloadState(receivedBytes: 0));
    try {
      final resolved = await cancellation.race(
        resolveStream(video.id, forDownload: true),
      );
      final option = resolved.option;
      final info = option.info;
      final dir = await videosDirectory();
      final fileName = sanitizeVideoFileName(
        video.title,
        video.id,
        option.container,
      );
      final destination = File('${dir.path}/$fileName');
      // InnerTube streams download through youtube_explode_dart;
      // NewPipeExtractor streams (no StreamInfo/client) over plain HTTP.
      final bytes = (info != null && resolved.client != null)
          ? ytClient.videos.streams.get(info, ytClient: resolved.client)
          : _httpDownloadBytes(option.url, resolved.headers);
      await writeDownloadAtomically(
        destination: destination,
        bytes: bytes,
        cancellation: cancellation,
        expectedBytes: option.sizeBytes > 0 ? option.sizeBytes : null,
        minimumBytes: 65536,
        idleTimeout: const Duration(seconds: 60),
        onProgress: (received, total) => _setState(
          video.id,
          VideoDownloadState(receivedBytes: received, totalBytes: total),
        ),
      );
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
      );
      downloaded.value = [
        entry,
        ...downloaded.value.where((v) => v.id != video.id),
      ];
      await _saveRegistry();
      return entry;
    } finally {
      _cancellations.remove(video.id);
      _setState(video.id, null);
    }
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
    downloaded.value = downloaded.value.where((v) => v.id != video.id).toList();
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
