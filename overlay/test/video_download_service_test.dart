import 'package:flutter_test/flutter_test.dart';
import 'package:musyn/services/video_download_service.dart';

VideoStreamOption option({
  required int height,
  String container = 'mp4',
  bool isHls = false,
  double bitrateKbps = 800,
  int sizeBytes = 1000,
}) => VideoStreamOption(
  url: Uri.parse('https://example.com/$height.$container'),
  width: height * 16 ~/ 9,
  height: height,
  container: container,
  qualityLabel: '${height}p',
  sizeBytes: sizeBytes,
  bitrateKbps: bitrateKbps,
  isHls: isHls,
);

void main() {
  group('selectBestVideoStream', () {
    test('streaming picks the highest resolution muxed stream', () {
      final best = selectBestVideoStream([
        option(height: 144),
        option(height: 360),
        option(height: 240),
      ], forDownload: false);
      expect(best?.height, 360);
    });

    test('streaming prefers direct muxed over higher HLS', () {
      final best = selectBestVideoStream([
        option(height: 360),
        option(height: 720, container: 'm3u8', isHls: true),
        option(height: 1080, container: 'm3u8', isHls: true),
      ], forDownload: false);
      expect(best?.isHls, isFalse);
      expect(best?.height, 360);
    });

    test('streaming falls back to HLS when no direct stream exists', () {
      final best = selectBestVideoStream([
        option(height: 360, container: 'm3u8', isHls: true),
        option(height: 720, container: 'm3u8', isHls: true),
      ], forDownload: false);
      expect(best?.isHls, isTrue);
      expect(best?.height, 720);
    });

    test('streaming prefers direct MP4, then other direct containers', () {
      final mp4 = selectBestVideoStream([
        option(height: 720, container: 'webm'),
        option(height: 360),
        option(height: 1080, container: 'm3u8', isHls: true),
      ], forDownload: false);
      expect(mp4?.container, 'mp4');
      expect(mp4?.height, 360);

      final webm = selectBestVideoStream([
        option(height: 720, container: 'webm'),
        option(height: 1080, container: 'm3u8', isHls: true),
      ], forDownload: false);
      expect(webm?.container, 'webm');
      expect(webm?.isHls, isFalse);
    });

    test('download never uses HLS and prefers MP4', () {
      final best = selectBestVideoStream([
        option(height: 720, container: 'm3u8', isHls: true),
        option(height: 360, container: 'webm'),
        option(height: 360),
      ], forDownload: true);
      expect(best?.container, 'mp4');
      expect(best?.height, 360);
    });

    test('download falls back to non-MP4 when no MP4 exists', () {
      final best = selectBestVideoStream([
        option(height: 240, container: 'webm'),
        option(height: 360, container: 'webm'),
      ], forDownload: true);
      expect(best?.height, 360);
    });

    test('returns null when nothing is downloadable', () {
      expect(selectBestVideoStream(const [], forDownload: true), isNull);
      expect(
        selectBestVideoStream([
          option(height: 720, container: 'm3u8', isHls: true),
        ], forDownload: true),
        isNull,
      );
    });

    test('bitrate breaks resolution ties', () {
      final best = selectBestVideoStream([
        option(height: 360, bitrateKbps: 500),
        option(height: 360, bitrateKbps: 900),
      ], forDownload: false);
      expect(best?.bitrateKbps, 900);
    });
  });

  group('NewPipeExtractor stream parsing', () {
    test('parseVideoResolutionHeight reads leading height', () {
      expect(parseVideoResolutionHeight('720p60'), 720);
      expect(parseVideoResolutionHeight('360p'), 360);
      expect(parseVideoResolutionHeight('144p'), 144);
      expect(parseVideoResolutionHeight(null), 0);
      expect(parseVideoResolutionHeight(''), 0);
      expect(parseVideoResolutionHeight('unknown'), 0);
    });

    test('normalizeVideoContainer maps format suffix/name', () {
      expect(normalizeVideoContainer('mp4', 'MPEG_4'), 'mp4');
      expect(normalizeVideoContainer(null, 'MPEG_4'), 'mp4');
      expect(normalizeVideoContainer('.webm', null), 'webm');
      expect(normalizeVideoContainer('3gp', null), '3gp');
      expect(normalizeVideoContainer(null, null), 'mp4');
      expect(normalizeVideoContainer('', ''), 'mp4');
    });
  });

  group('videoPlaybackClients', () {
    String? clientName(dynamic client) =>
        client.payload['context']?['client']?['clientName']?.toString();

    test('ANDROID first (its muxed URL is served), then fallbacks', () {
      final names = videoPlaybackClients().map(clientName).toList();
      // ANDROID_VR's muxed URL is PO-token enforced (HTTP 403), so it must
      // not lead; VISIONOS/IOS have no muxed formats, only HLS.
      expect(names.take(5), [
        'ANDROID',
        'ANDROID_VR',
        'VISIONOS',
        'IOS',
        'WEB',
      ]);
    });

    test('no duplicate clients', () {
      final names = videoPlaybackClients().map(clientName).toList();
      expect(names.toSet(), hasLength(names.length));
    });
  });

  group('sanitizeVideoFileName', () {
    test('strips unsafe characters and appends the video id', () {
      expect(
        sanitizeVideoFileName('My Video: "Live" / 2026?', 'abc123_-X', 'mp4'),
        'My Video Live 2026 [abc123_-X].mp4',
      );
    });

    test('falls back for empty titles and extensions', () {
      expect(sanitizeVideoFileName('!!!', 'id1', ''), 'video [id1].mp4');
    });

    test('truncates very long titles', () {
      final name = sanitizeVideoFileName('a' * 200, 'id1', 'webm');
      expect(name.length, lessThan(100));
      expect(name.endsWith('[id1].webm'), isTrue);
    });
  });

  group('downloaded videos registry', () {
    const video = DownloadedVideo(
      id: 'abc123',
      title: 'A video',
      author: 'Channel',
      thumbnailUrl: 'https://img.youtube.com/vi/abc123/hqdefault.jpg',
      fileName: 'A video [abc123].mp4',
      sizeBytes: 12345678,
      downloadedAtMs: 1700000000000,
      durationSeconds: 754,
      qualityLabel: '360p',
    );

    test('encode/decode round-trips', () {
      final decoded = decodeDownloadedVideos(encodeDownloadedVideos([video]));
      expect(decoded, hasLength(1));
      expect(decoded.single.id, video.id);
      expect(decoded.single.title, video.title);
      expect(decoded.single.fileName, video.fileName);
      expect(decoded.single.sizeBytes, video.sizeBytes);
      expect(decoded.single.durationSeconds, video.durationSeconds);
      expect(decoded.single.qualityLabel, video.qualityLabel);
    });

    test('decode tolerates empty and malformed registries', () {
      expect(decodeDownloadedVideos(''), isEmpty);
      expect(decodeDownloadedVideos('{"not":"a list"}'), isEmpty);
      expect(
        decodeDownloadedVideos('[{"id":"","fileName":"x.mp4"}, 42]'),
        isEmpty,
      );
    });
  });

  group('formatters', () {
    test('formatVideoBytes', () {
      expect(formatVideoBytes(0), '0 B');
      expect(formatVideoBytes(512), '512 B');
      expect(formatVideoBytes(1536), '1.5 KB');
      expect(formatVideoBytes(12 * 1024 * 1024), '12.0 MB');
    });

    test('formatVideoDuration', () {
      expect(formatVideoDuration(null), '');
      expect(formatVideoDuration(65), '1:05');
      expect(formatVideoDuration(3725), '1:02:05');
    });
  });

  group('chunked download planning', () {
    test('planDownloadChunk ranges and completion', () {
      expect(planDownloadChunk(0, chunkBytes: 100), (start: 0, end: 99));
      expect(
        planDownloadChunk(100, totalBytes: 250, chunkBytes: 100),
        (start: 100, end: 199),
      );
      expect(
        planDownloadChunk(200, totalBytes: 250, chunkBytes: 100),
        (start: 200, end: 249),
      );
      expect(planDownloadChunk(250, totalBytes: 250), isNull);
      expect(planDownloadChunk(300, totalBytes: 250), isNull);
    });

    test('parseContentRangeTotal', () {
      expect(parseContentRangeTotal('bytes 0-1023/123456'), 123456);
      expect(parseContentRangeTotal('bytes 0-1023/*'), isNull);
      expect(parseContentRangeTotal(null), isNull);
      expect(parseContentRangeTotal('garbage'), isNull);
    });

    test('normalizeAudioContainer prefers m4a', () {
      expect(normalizeAudioContainer('m4a', null), 'm4a');
      expect(normalizeAudioContainer(null, 'MPEG_4'), 'm4a');
      expect(normalizeAudioContainer('webm', null), 'webm');
      expect(normalizeAudioContainer(null, null), 'm4a');
    });
  });

  group('download options sorting', () {
    VideoDownloadOption opt(
      String kind,
      int height,
      String container,
      double bitrate,
    ) => VideoDownloadOption(
      kind: kind,
      label: kind,
      resolved: ResolvedVideoStream(
        option: VideoStreamOption(
          url: Uri.parse('https://example.com/$kind$height.$container'),
          width: height * 16 ~/ 9,
          height: height,
          container: container,
          qualityLabel: '${height}p',
          sizeBytes: 0,
          bitrateKbps: bitrate,
        ),
        headers: const {},
      ),
    );

    test('videos first by height, then audio m4a by bitrate', () {
      final sorted = sortDownloadOptions([
        opt(DownloadedVideo.kindAudio, 0, 'webm', 160),
        opt(DownloadedVideo.kindVideo, 360, 'mp4', 800),
        opt(DownloadedVideo.kindAudio, 0, 'm4a', 128),
        opt(DownloadedVideo.kindVideo, 720, 'webm', 2000),
        opt(DownloadedVideo.kindVideo, 720, 'mp4', 1800),
      ]);
      expect(
        sorted.map((o) => '${o.kind}/${o.resolved.option.container}'),
        ['video/mp4', 'video/webm', 'video/mp4', 'audio/m4a', 'audio/webm'],
      );
      expect(sorted.first.resolved.option.height, 720);
    });
  });

  group('registry kind', () {
    test('audio kind round-trips, old entries default to video', () {
      const audio = DownloadedVideo(
        id: 'abc123',
        title: 'A video',
        author: 'Channel',
        thumbnailUrl: '',
        fileName: 'A video (audio) [abc123].m4a',
        sizeBytes: 1000,
        downloadedAtMs: 1700000000000,
        qualityLabel: 'Audio · M4A 128 kbps',
        kind: DownloadedVideo.kindAudio,
      );
      final decoded = decodeDownloadedVideos(encodeDownloadedVideos([audio]));
      expect(decoded.single.kind, DownloadedVideo.kindAudio);
      expect(decoded.single.isAudio, isTrue);

      final legacy = decodeDownloadedVideos(
        '[{"id":"x1","title":"Old","fileName":"Old [x1].mp4",'
        '"sizeBytes":5,"downloadedAtMs":1}]',
      );
      expect(legacy.single.kind, DownloadedVideo.kindVideo);
      expect(legacy.single.isAudio, isFalse);
    });
  });

  group('audio downloads are songs', () {
    test('songMapForDownloadedAudio carries song metadata', () {
      const video = MusynVideo(
        id: 'abc123',
        title: 'A song',
        author: 'Channel',
        thumbnailUrl: 'https://example.com/t.jpg',
        durationSeconds: 213,
      );
      final song = songMapForDownloadedAudio(video);
      expect(song['ytid'], 'abc123');
      expect(song['title'], 'A song');
      expect(song['artist'], 'Channel');
      expect(song['highResImage'], 'https://example.com/t.jpg');
      expect(song['image'], 'https://example.com/t.jpg');
      expect(song['duration'], 213);
    });

    test('legacyAudioDownloads picks only audio entries to migrate', () {
      DownloadedVideo entry(String id, String kind) => DownloadedVideo(
        id: id,
        title: id,
        author: '',
        thumbnailUrl: '',
        fileName: '$id.bin',
        sizeBytes: 1,
        downloadedAtMs: 1,
        kind: kind,
      );
      final entries = [
        entry('v1', DownloadedVideo.kindVideo),
        entry('a1', DownloadedVideo.kindAudio),
        entry('v2', DownloadedVideo.kindVideo),
      ];
      expect(legacyAudioDownloads(entries).map((v) => v.id), ['a1']);
      expect(legacyAudioDownloads(const []), isEmpty);
    });
  });

  group('iOS HLS playback', () {
    test('preferHls picks the highest HLS stream over direct muxed', () {
      final best = selectBestVideoStream(
        [
          option(height: 360),
          option(height: 720, container: 'm3u8', isHls: true),
          option(height: 1080, container: 'm3u8', isHls: true),
        ],
        forDownload: false,
        preferHls: true,
      );
      expect(best?.isHls, isTrue);
      expect(best?.height, 1080);
    });

    test('preferHls still never downloads HLS', () {
      final best = selectBestVideoStream(
        [
          option(height: 360),
          option(height: 1080, container: 'm3u8', isHls: true),
        ],
        forDownload: true,
        preferHls: true,
      );
      expect(best?.isHls, isFalse);
      expect(best?.height, 360);
    });

    test('preferHls falls back to direct when no HLS exists', () {
      final best = selectBestVideoStream(
        [option(height: 360)],
        forDownload: false,
        preferHls: true,
      );
      expect(best?.height, 360);
    });

    test('extractHlsManifestUrl reads a playable response', () {
      final url = extractHlsManifestUrl({
        'playabilityStatus': {'status': 'OK'},
        'streamingData': {
          'hlsManifestUrl': 'https://example.com/master.m3u8',
        },
      });
      expect(url.toString(), 'https://example.com/master.m3u8');
    });

    test('extractHlsManifestUrl rejects unplayable/missing HLS', () {
      expect(
        extractHlsManifestUrl({
          'playabilityStatus': {'status': 'UNPLAYABLE'},
          'streamingData': {
            'hlsManifestUrl': 'https://example.com/master.m3u8',
          },
        }),
        isNull,
      );
      expect(
        extractHlsManifestUrl({
          'playabilityStatus': {'status': 'OK'},
          'streamingData': <String, dynamic>{},
        }),
        isNull,
      );
      expect(extractHlsManifestUrl(const {}), isNull);
    });

    test('iOS client order puts Apple HLS clients first', () {
      String nameOf(dynamic client) =>
          client.payload['context']['client']['clientName'] as String;
      final iosNames = videoPlaybackClients(ios: true).map(nameOf).toList();
      expect(iosNames.first, 'VISIONOS');
      expect(iosNames[1], 'IOS');
      expect(
        iosNames.indexOf('ANDROID'),
        greaterThan(iosNames.indexOf('IOS')),
      );
      final defaultNames = videoPlaybackClients().map(nameOf).toList();
      expect(defaultNames.first, 'ANDROID');
    });

    test('source labels identify candidate client and stream type', () {
      expect(
        streamSourceLabel('IOS', option(height: 0, container: 'm3u8', isHls: true)),
        'IOS HLS 0p',
      );
      expect(streamSourceLabel('ANDROID', option(height: 360)), 'ANDROID MP4 360p');
      expect(
        streamSourceLabel(
          'VISIONOS',
          VideoStreamOption(
            url: Uri.parse('https://example.com/playlist/index.m3u8'),
            width: 0,
            height: 0,
            container: 'm3u8',
            qualityLabel: 'HLS',
            sizeBytes: 0,
            bitrateKbps: 0,
            isHls: true,
          ),
        ),
        'VISIONOS HLS',
      );
    });

    test('parseWatchPageTokens extracts STS and visitorData', () {
      final tokens = parseWatchPageTokens(
        'ytcfg.set({"STS":20795001,"INNERTUBE_CONTEXT":{"client":'
        '{"visitorData":"Cgtabc123"}}}',
      );
      expect(tokens.sts, '20795001');
      expect(tokens.visitorData, 'Cgtabc123');
      final none = parseWatchPageTokens('<html>no tokens</html>');
      expect(none.sts, isNull);
      expect(none.visitorData, isNull);
    });

    test('streamingDataKeysSummary reports SABR-only keys', () {
      expect(
        streamingDataKeysSummary({
          'streamingData': {
            'serverAbrStreamingUrl': 'https://example.com/sabr',
            'adaptiveFormats': [],
          },
        }),
        'keys: serverAbrStreamingUrl,adaptiveFormats',
      );
      expect(streamingDataKeysSummary(const {}), 'keys: none');
    });

    test('parseWebViewExtraction reads HLS from JS JSON string', () {
      final result = parseWebViewExtraction(
        '{"host":"m.youtube.com","status":"OK",'
        '"keys":["hlsManifestUrl","formats"],'
        '"hls":"https://example.com/playlist/index.m3u8"}',
      );
      expect(result.hlsUrl?.host, 'example.com');
      expect(result.hasStream, isTrue);
      expect(result.detail, contains('m.youtube.com'));
    });

    test('parseWebViewExtraction reads muxed and rejects hostless', () {
      final muxed = parseWebViewExtraction({
        'muxed': 'https://example.com/videoplayback',
        'height': 360,
        'mime': 'video/mp4; codecs="avc1"',
      });
      expect(muxed.muxedUrl, isNotNull);
      expect(muxed.height, 360);
      expect(muxed.container, 'mp4');
      final hostless = parseWebViewExtraction({'hls': '/relative.m3u8'});
      expect(hostless.hasStream, isFalse);
      expect(parseWebViewExtraction('garbage').hasStream, isFalse);
      expect(parseWebViewExtraction(null).hasStream, isFalse);
    });

    test('isHlsOption detects HLS by flag, container and URL', () {
      expect(isHlsOption(option(height: 720, container: 'm3u8')), isTrue);
      expect(isHlsOption(option(height: 720, isHls: true)), isTrue);
      expect(isHlsOption(option(height: 360)), isFalse);
    });
  });
}
