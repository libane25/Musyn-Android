import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:musyn/services/audio/audio_runtime.dart';
import 'package:musyn/services/logger_service.dart';
import 'package:musyn/services/video_download_service.dart';
import 'package:musyn/theme/app_themes.dart';
import 'package:musyn/widgets/video_download_sheet.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Plays one YouTube video, streamed directly from YouTube's CDN or from
/// the offline download when one exists. Music playback is paused as soon
/// as the video starts so the two never play over each other.
///
/// Video/Audio mode: Video mode is the native player; Audio mode hands
/// playback to the music audio handler (background play, notification,
/// mini-player) at the same position. Backgrounding the app in Video
/// mode switches to Audio mode automatically so the sound keeps going:
/// the audio stream is primed (pre-resolved) while the video plays in
/// the foreground, and the handoff triggers on inactive/hidden/paused
/// using the last known playing state, because by the time `paused`
/// arrives the platform player may already report not-playing.
class VideoPlayerPage extends StatefulWidget {
  const VideoPlayerPage({super.key, required this.video, this.downloaded});

  final MusynVideo video;

  /// Set when opened from Downloaded videos; playback then uses the file.
  final DownloadedVideo? downloaded;

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

enum _PlayerMode { video, audio }

class _VideoPlayerPageState extends State<VideoPlayerPage>
    with WidgetsBindingObserver {
  final _service = VideoDownloadService.instance;

  VideoPlayerController? _controller;
  String? _qualityLabel;
  bool _offline = false;
  bool _loading = true;
  String? _error;
  String? _errorDetail;
  bool _fullscreen = false;
  bool _controlsVisible = true;
  double? _dragSeconds;
  Timer? _hideControlsTimer;
  Timer? _backgroundHandoffTimer;
  int _loadToken = 0;
  _PlayerMode _mode = _PlayerMode.video;
  AppLifecycleState _lifecycle = AppLifecycleState.resumed;

  /// Last playing state seen while the app was in the foreground.
  /// Minimizing can make the platform player report paused before the
  /// lifecycle callback runs, so the background handoff must not rely
  /// on `controller.value.isPlaying` at that moment.
  bool _videoWasPlaying = false;
  Duration _lastKnownPosition = Duration.zero;
  bool _handoffInProgress = false;
  bool _audioPrimed = false;

  /// Offscreen WKWebView used only to extract stream URLs on iOS
  /// when InnerTube returns SABR-only responses. Hosted 2x2 and
  /// invisible during loading; the page is never shown and its
  /// player never plays (WKWebView requires a user action for media
  /// playback by default, and the script pauses/mutes any video
  /// element), so there are no ads and no embedded player UI.
  WebViewController? _extractionController;

  /// Last rebuild-relevant controller state, to avoid setState storms:
  /// the controller notifies many times per second while playing.
  (int, bool, bool, int)? _lastControllerSnapshot;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Background play: leaving the app in Video mode hands playback to
    // the music audio handler (Audio mode) so audio continues with the
    // notification/mini-player. Returning keeps Audio mode; the user
    // can switch back to Video, resuming at the audio position.
    //
    // Trigger on inactive/hidden as well as paused: waiting for
    // `paused` alone is too late — the platform player may already
    // report not-playing by then, and starting stream resolution
    // only after backgrounding can be throttled/killed. `inactive`
    // is debounced briefly so a transient interruption that returns
    // straight to resumed (notification shade peek, system dialog)
    // does not switch modes; hidden/paused mean the app really left
    // the foreground, so hand off immediately.
    _lifecycle = state;
    if (state == AppLifecycleState.resumed) {
      _backgroundHandoffTimer?.cancel();
      _backgroundHandoffTimer = null;
      return;
    }
    if (_mode != _PlayerMode.video || _handoffInProgress) return;
    final playing =
        (_controller?.value.isPlaying ?? false) || _videoWasPlaying;
    if (!playing) return;
    if (state == AppLifecycleState.inactive) {
      _backgroundHandoffTimer ??= Timer(
        const Duration(milliseconds: 600),
        () {
          _backgroundHandoffTimer = null;
          if (_lifecycle != AppLifecycleState.resumed &&
              _mode == _PlayerMode.video &&
              !_handoffInProgress) {
            unawaited(_setMode(_PlayerMode.audio, fromBackground: true));
          }
        },
      );
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _backgroundHandoffTimer?.cancel();
      _backgroundHandoffTimer = null;
      unawaited(_setMode(_PlayerMode.audio, fromBackground: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loadToken++;
    _hideControlsTimer?.cancel();
    _backgroundHandoffTimer?.cancel();
    _extractionController = null;
    _controller?.removeListener(_onControllerChanged);
    unawaited(_controller?.dispose() ?? Future<void>.value());
    if (_fullscreen) unawaited(_restoreSystemUi());
    super.dispose();
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    setState(() {
      _loading = true;
      _error = null;
      _errorDetail = null;
    });
    try {
      await _service.load();
      final downloaded =
          widget.downloaded ?? _service.downloadedVideo(widget.video.id);
      File? offlineFile;
      if (downloaded != null) {
        final file = await _service.fileFor(downloaded);
        if (await file.exists()) offlineFile = file;
      }
      if (!mounted || token != _loadToken) return;
      // Never let music and video audio overlap.
      if (isAudioHandlerInitialized) unawaited(audioHandler.pause());
      if (offlineFile != null && downloaded != null) {
        await _loadOffline(offlineFile, downloaded, token);
      } else {
        await _loadStreaming(token);
      }
    } catch (error, stackTrace) {
      logger.log(
        'Video playback failed for ${widget.video.id}',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && token == _loadToken) {
        setState(() {
          _loading = false;
          _error =
              'Could not load this video. Check your connection and '
              'try again.';
          _errorDetail = error is _VideoLoadException
              ? error.detail
              : '$error';
        });
      }
    }
  }

  Future<void> _loadOffline(
    File file,
    DownloadedVideo downloaded,
    int token,
  ) async {
    final controller = VideoPlayerController.file(file);
    await controller.initialize();
    if (!mounted || token != _loadToken) {
      await controller.dispose();
      return;
    }
    final previous = _controller;
    previous?.removeListener(_onControllerChanged);
    if (previous != null) unawaited(previous.dispose());
    _controller = controller..addListener(_onControllerChanged);
    _offline = true;
    _qualityLabel = downloaded.qualityLabel.isEmpty
        ? null
        : downloaded.qualityLabel;
    await controller.play();
    if (mounted && token == _loadToken) {
      setState(() => _loading = false);
      _scheduleHideControls();
    }
  }

  Future<void> _loadStreaming(int token) async {
    // Try each resolved candidate in turn: a stream can resolve and
    // validate yet still be rejected by the platform player
    // (AVPlayer/ExoPlayer), so one failure must not end playback
    // when another client/stream type might work.
    final failures = <String>[];
    await for (final resolved in _service.playbackCandidates(
      widget.video.id,
      webViewExtractor: (!Platform.isIOS)
          ? null
          : (videoId, errors) => _extractViaWebView(videoId, errors),
    )) {
      if (!mounted || token != _loadToken) return;
      final label = resolved.sourceLabel.isEmpty
          ? resolved.option.container.toUpperCase()
          : resolved.sourceLabel;
      final controller = VideoPlayerController.networkUrl(
        resolved.option.url,
        httpHeaders: resolved.headers,
        formatHint: isHlsOption(resolved.option) ? VideoFormat.hls : null,
      );
      try {
        await controller.initialize().timeout(
          const Duration(seconds: 25),
        );
        if (controller.value.hasError) {
          throw StateError(
            controller.value.errorDescription ?? 'player error',
          );
        }
      } catch (error) {
        failures.add('$label: $error');
        logger.log(
          'Video candidate $label failed for ${widget.video.id}: $error',
        );
        await controller.dispose();
        continue;
      }
      if (!mounted || token != _loadToken) {
        await controller.dispose();
        return;
      }
      final previous = _controller;
      previous?.removeListener(_onControllerChanged);
      if (previous != null) unawaited(previous.dispose());
      _controller = controller..addListener(_onControllerChanged);
      _offline = false;
      _qualityLabel = resolved.option.qualityLabel.isEmpty
          ? null
          : resolved.option.qualityLabel;
      await controller.play();
      if (mounted && token == _loadToken) {
        setState(() => _loading = false);
        _scheduleHideControls();
      }
      return;
    }
    final resolveErrors = _service.lastPlaybackResolveErrors;
    throw _VideoLoadException(
      [
        ...failures,
        for (final e in resolveErrors)
          if (!failures.any((f) => f.startsWith(e.split(':').first))) e,
      ].join('\n'),
    );
  }

  /// Loads the watch page in an offscreen WKWebView (iPhone Safari
  /// identity, so YouTube serves the mobile player response) and
  /// extracts hlsManifestUrl / direct muxed URL from
  /// ytInitialPlayerResponse, falling back to a page-context
  /// InnerTube player fetch (carries the browser session cookies and
  /// visitorData). Polls for ~15s. EU consent: a SOCS cookie is set
  /// before loading (same approach as yt-dlp) and a consent redirect
  /// is handled by clicking "Reject all" if it still appears.
  Future<WebViewStreamExtraction?> _extractViaWebView(
    String videoId,
    List<String> errors,
  ) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{6,20}$').hasMatch(videoId)) return null;
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
        'Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 '
        'Mobile/15E148 Safari/604.1',
      );
    if (!mounted) return null;
    setState(() => _extractionController = controller);
    try {
      try {
        await WebViewCookieManager().setCookie(
          const WebViewCookie(
            name: 'SOCS',
            value: 'CAESEwgDEgk2NjM2NjM2NjQaAmVuIAEaBgiA_LyaBg',
            domain: '.youtube.com',
            path: '/',
          ),
        );
      } catch (_) {}
      await controller.loadRequest(
        Uri.parse('https://m.youtube.com/watch?v=$videoId'),
      );
      final script = _extractionScript(videoId);
      WebViewStreamExtraction? last;
      for (var attempt = 0; attempt < 30; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!mounted) return null;
        try {
          final raw = await controller.runJavaScriptReturningResult(script);
          last = parseWebViewExtraction(raw);
          if (last.hasStream) return last;
          if (last.detail.contains('consent')) {
            await controller.runJavaScript(
              "var b=[...document.querySelectorAll('button')]"
              ".find(e=>/reject all/i.test(e.textContent||''));"
              "if(b)b.click();",
            );
          }
        } catch (error) {
          logger.log('WebView extraction poll failed: $error');
        }
      }
      return last;
    } finally {
      try {
        await controller.loadRequest(Uri.parse('about:blank'));
      } catch (_) {}
      if (mounted && identical(_extractionController, controller)) {
        setState(() => _extractionController = null);
      }
    }
  }

  String _extractionScript(String videoId) => '''
(function(){
  try {
    var out = {host: location.host};
    var v = document.querySelector('video');
    if (v) { try { v.pause(); v.muted = true; } catch (e) {} }
    if (location.host.indexOf('consent') === 0) {
      out.error = 'consent page';
      return JSON.stringify(out);
    }
    function collect(pr, prefix) {
      if (!pr) return;
      if (pr.playabilityStatus) out.status = pr.playabilityStatus.status;
      var sd = pr.streamingData;
      if (!sd) return;
      out[prefix + 'keys'] = Object.keys(sd);
      if (sd.hlsManifestUrl) out.hls = sd.hlsManifestUrl;
      var fmts = (sd.formats || []).filter(function(f){ return f.url; });
      fmts.sort(function(a, b){ return (b.height||0) - (a.height||0); });
      if (fmts.length && !out.muxed) {
        out.muxed = fmts[0].url;
        out.height = fmts[0].height || 0;
        out.mime = fmts[0].mimeType || '';
      }
    }
    collect(window.ytInitialPlayerResponse, '');
    if (!out.hls && !out.muxed) {
      if (!window.__musynFetch) {
        window.__musynFetch = 'pending';
        var cfg = (window.ytcfg && window.ytcfg.data_) || {};
        var client = {
          clientName: 'IOS', clientVersion: '21.26.4',
          deviceMake: 'Apple', deviceModel: 'iPhone16,2',
          osName: 'iOS', osVersion: '18.5.22F76',
          hl: 'en', gl: 'SE'
        };
        if (cfg.VISITOR_DATA) client.visitorData = cfg.VISITOR_DATA;
        fetch('/youtubei/v1/player?prettyPrint=false', {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'X-Youtube-Client-Name': '5',
            'X-Youtube-Client-Version': '21.26.4'
          },
          body: JSON.stringify({
            context: {client: client},
            videoId: '$videoId',
            contentCheckOk: true, racyCheckOk: true
          })
        }).then(function(r){ return r.json(); })
          .then(function(j){ window.__musynFetch = j; })
          .catch(function(e){ window.__musynFetch = {error: String(e)}; });
      } else if (typeof window.__musynFetch === 'object') {
        collect(window.__musynFetch, 'fetch');
        if (window.__musynFetch.error) out.error = window.__musynFetch.error;
      }
    }
    return JSON.stringify(out);
  } catch (e) {
    return JSON.stringify({host: location.host, error: String(e)});
  }
})()
''';

  void _onControllerChanged() {
    if (!mounted) return;
    final value = _controller?.value;
    if (value == null) return;
    if (_lifecycle == AppLifecycleState.resumed &&
        _mode == _PlayerMode.video) {
      _videoWasPlaying = value.isPlaying;
      if (value.position > Duration.zero) {
        _lastKnownPosition = value.position;
      }
      // Pre-resolve the audio stream while in the foreground so a
      // background handoff is just play+seek, with no network
      // resolution starting after the app is minimized.
      if (value.isPlaying && !_audioPrimed && isAudioHandlerInitialized) {
        _audioPrimed = true;
        unawaited(audioHandler.primeSong(_songMap()));
      }
    }
    final snapshot = (
      value.position.inSeconds,
      value.isPlaying,
      value.isBuffering,
      value.duration.inSeconds,
    );
    if (snapshot == _lastControllerSnapshot && _dragSeconds == null) return;
    _lastControllerSnapshot = snapshot;
    setState(() {});
  }

  Map<String, dynamic> _songMap() => {
    'ytid': widget.video.id,
    'title': widget.video.title,
    'artist': widget.video.author,
    'videoAuthor': widget.video.author,
    'highResImage': widget.video.thumbnailUrl,
    'image': widget.video.thumbnailUrl,
    'duration': widget.video.durationSeconds,
    'isLive': widget.video.isLive,
  };

  /// Switches between Video and Audio mode, carrying the position over.
  /// [fromBackground] is the minimize handoff: no haptics, position
  /// from the last foreground observation, and playback is explicitly
  /// (re)started after the seek so audio cannot sit loaded-but-paused.
  Future<void> _setMode(
    _PlayerMode mode, {
    bool fromBackground = false,
  }) async {
    if (mode == _mode || _handoffInProgress) return;
    if (!fromBackground) HapticFeedback.selectionClick();
    if (mode == _PlayerMode.audio) {
      _handoffInProgress = true;
      try {
        final controllerPosition =
            _controller?.value.position ?? Duration.zero;
        final position = controllerPosition > _lastKnownPosition
            ? controllerPosition
            : _lastKnownPosition;
        if (mounted) setState(() => _mode = _PlayerMode.audio);
        if (_fullscreen && !fromBackground) {
          unawaited(_setFullscreen(false));
        }
        await _controller?.pause();
        if (!isAudioHandlerInitialized) return;
        await audioHandler.playSingleSong(_songMap());
        if (position > const Duration(seconds: 2)) {
          try {
            await audioHandler.audioPlayer.seek(position);
          } catch (_) {}
        }
        if (!audioHandler.audioPlayer.playing) {
          await audioHandler.play();
        }
        logger.log(
          'Video player audio handoff for ${widget.video.id} '
          'at ${position.inSeconds}s'
          '${fromBackground ? ' (background)' : ''}',
        );
      } finally {
        _handoffInProgress = false;
      }
    } else {
      var position = _controller?.value.position ?? Duration.zero;
      if (isAudioHandlerInitialized &&
          audioHandler.currentPlayingYtid.value == widget.video.id) {
        position = audioHandler.audioPlayer.position;
      }
      setState(() => _mode = _PlayerMode.video);
      if (isAudioHandlerInitialized) unawaited(audioHandler.pause());
      final controller = _controller;
      if (controller != null && controller.value.isInitialized) {
        if (position > Duration.zero) await controller.seekTo(position);
        await controller.play();
        _scheduleHideControls();
      } else if (_error == null && !_loading) {
        unawaited(_load());
      }
    }
  }

  void _scheduleHideControls() {
    _hideControlsTimer?.cancel();
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && (_controller?.value.isPlaying ?? false)) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleHideControls();
  }

  Future<void> _togglePlayPause() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (controller.value.isPlaying) {
      _videoWasPlaying = false;
      await controller.pause();
      _hideControlsTimer?.cancel();
      if (mounted) setState(() => _controlsVisible = true);
    } else {
      if (controller.value.position >= controller.value.duration &&
          controller.value.duration > Duration.zero) {
        await controller.seekTo(Duration.zero);
      }
      if (isAudioHandlerInitialized) unawaited(audioHandler.pause());
      await controller.play();
      _scheduleHideControls();
    }
  }

  Future<void> _setFullscreen(bool fullscreen) async {
    setState(() {
      _fullscreen = fullscreen;
      _controlsVisible = true;
    });
    if (fullscreen) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await _restoreSystemUi();
    }
    _scheduleHideControls();
  }

  Future<void> _restoreSystemUi() async {
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  void _download() {
    unawaited(showVideoDownloadSheet(context, video: widget.video));
  }

  @override
  Widget build(BuildContext context) {
    final isDark = isAppDarkMode(context);
    return PopScope(
      canPop: !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _fullscreen) unawaited(_setFullscreen(false));
      },
      child: CupertinoPageScaffold(
        backgroundColor: _fullscreen
            ? CupertinoColors.black
            : musynCanvas(isDark),
        navigationBar: _fullscreen
            ? null
            : CupertinoNavigationBar(
                middle: const Text('Video'),
                trailing: _downloadButton(),
              ),
        child: SafeArea(
          top: !_fullscreen,
          bottom: !_fullscreen,
          left: !_fullscreen,
          right: !_fullscreen,
          child: _fullscreen
              ? _videoArea()
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _videoArea(),
                    Expanded(child: _details(isDark)),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _details(bool isDark) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.video.title,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            [
              if (widget.video.author.isNotEmpty) widget.video.author,
              if (_qualityLabel != null && _qualityLabel!.isNotEmpty)
                _qualityLabel!,
              if (_offline) 'Downloaded' else 'Streaming',
            ].join(' · '),
            style: TextStyle(
              fontSize: 14,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: CupertinoSlidingSegmentedControl<_PlayerMode>(
              groupValue: _mode,
              children: const {
                _PlayerMode.video: Padding(
                  padding: EdgeInsets.symmetric(vertical: 6),
                  child: Text('Video'),
                ),
                _PlayerMode.audio: Padding(
                  padding: EdgeInsets.symmetric(vertical: 6),
                  child: Text('Audio · background'),
                ),
              },
              onValueChanged: (mode) {
                if (mode != null) unawaited(_setMode(mode));
              },
            ),
          ),
          const SizedBox(height: 16),
          _downloadRow(),
        ],
      ),
    );
  }

  Widget _downloadButton() {
    return ValueListenableBuilder<Map<String, VideoDownloadState>>(
      valueListenable: _service.activeDownloads,
      builder: (context, active, _) {
        return ValueListenableBuilder<List<DownloadedVideo>>(
          valueListenable: _service.downloaded,
          builder: (context, downloaded, _) {
            final isSaved = downloaded.any(
              (v) => v.id == widget.video.id && !v.isAudio,
            );
            final state = active[widget.video.id];
            return CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: state != null
                  ? () => _service.cancelDownload(widget.video.id)
                  : () => _download(),
              child: Icon(
                state != null
                    ? CupertinoIcons.xmark_circle
                    : isSaved
                    ? CupertinoIcons.checkmark_circle_fill
                    : CupertinoIcons.arrow_down_circle,
                semanticLabel: state != null
                    ? 'Cancel download'
                    : isSaved
                    ? 'Downloaded'
                    : 'Download video',
              ),
            );
          },
        );
      },
    );
  }

  Widget _downloadRow() {
    return ValueListenableBuilder<Map<String, VideoDownloadState>>(
      valueListenable: _service.activeDownloads,
      builder: (context, active, _) {
        return ValueListenableBuilder<List<DownloadedVideo>>(
          valueListenable: _service.downloaded,
          builder: (context, downloaded, _) {
            final saved = downloaded
                .where((v) => v.id == widget.video.id && !v.isAudio)
                .firstOrNull;
            final state = active[widget.video.id];
            if (state != null) {
              final progress = state.progress;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    state.cancelling
                        ? 'Cancelling…'
                        : progress == null
                        ? 'Downloading… ${formatVideoBytes(state.receivedBytes)}'
                        : 'Downloading… ${(progress * 100).floor()}% '
                              '(${formatVideoBytes(state.receivedBytes)} of '
                              '${formatVideoBytes(state.totalBytes ?? 0)})',
                    style: const TextStyle(fontSize: 14),
                  ),
                  const SizedBox(height: 8),
                  if (progress != null)
                    SizedBox(
                      height: 3,
                      child: FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: progress,
                        child: ColoredBox(
                          color: CupertinoTheme.of(context).primaryColor,
                        ),
                      ),
                    ),
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: state.cancelling
                        ? null
                        : () => _service.cancelDownload(widget.video.id),
                    child: const Text('Cancel download'),
                  ),
                ],
              );
            }
            if (saved != null) {
              return Row(
                children: [
                  const Icon(
                    CupertinoIcons.checkmark_circle_fill,
                    size: 20,
                    color: CupertinoColors.activeGreen,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Saved offline · ${formatVideoBytes(saved.sizeBytes)}',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: _download,
                    child: const Text('More options'),
                  ),
                ],
              );
            }
            return CupertinoButton.filled(
              onPressed: _download,
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.arrow_down_circle, size: 18),
                  SizedBox(width: 8),
                  Text('Download video'),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _videoArea() {
    final controller = _controller;
    final value = controller?.value;
    final aspect =
        (value != null && value.isInitialized && value.aspectRatio > 0)
        ? value.aspectRatio
        : 16 / 9;
    final video = AspectRatio(
      aspectRatio: aspect,
      child: ColoredBox(
        color: CupertinoColors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (controller != null && value!.isInitialized)
              VideoPlayer(controller)
            else if (widget.video.thumbnailUrl.isNotEmpty)
              CachedNetworkImage(
                imageUrl: widget.video.thumbnailUrl,
                fit: BoxFit.cover,
                memCacheWidth: 960,
                fadeInDuration: const Duration(milliseconds: 250),
                placeholder: (_, _) =>
                    const ColoredBox(color: CupertinoColors.black),
                errorWidget: (_, _, _) => const SizedBox.shrink(),
              ),
            if (_mode == _PlayerMode.audio) _audioModeOverlay(),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              onDoubleTap: () => unawaited(_togglePlayPause()),
              child: const SizedBox.expand(),
            ),
            if (_extractionController != null)
              Positioned(
                left: 0,
                top: 0,
                width: 2,
                height: 2,
                child: Opacity(
                  opacity: 0.01,
                  child: IgnorePointer(
                    child: WebViewWidget(controller: _extractionController!),
                  ),
                ),
              ),
            if (_loading || (value?.isBuffering ?? false))
              const Center(child: CupertinoActivityIndicator(radius: 16)),
            if (_error != null) _errorOverlay(),
            if (_error == null && value != null && _mode == _PlayerMode.video)
              AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: _controlsOverlay(value),
                ),
              ),
          ],
        ),
      ),
    );
    if (_fullscreen) {
      return Center(
        child: AspectRatio(aspectRatio: aspect, child: video),
      );
    }
    return video;
  }

  Widget _audioModeOverlay() {
    return ColoredBox(
      color: const Color(0x99000000),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              CupertinoIcons.music_note,
              color: CupertinoColors.white,
              size: 40,
            ),
            const SizedBox(height: 10),
            const Text(
              'Playing audio in background',
              style: TextStyle(color: CupertinoColors.white, fontSize: 15),
            ),
            const SizedBox(height: 4),
            const Text(
              'Use the mini-player or notification to control it',
              style: TextStyle(color: Color(0xCCFFFFFF), fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    return ColoredBox(
      color: const Color(0xB3000000),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                CupertinoIcons.exclamationmark_triangle,
                color: CupertinoColors.white,
                size: 32,
              ),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: CupertinoColors.white),
              ),
              if (_errorDetail != null && _errorDetail!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  _errorDetail!,
                  textAlign: TextAlign.center,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupertinoColors.systemGrey2,
                    fontSize: 11,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              CupertinoButton.filled(
                onPressed: () => unawaited(_load()),
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _controlsOverlay(VideoPlayerValue value) {
    final durationSeconds = value.duration.inSeconds.toDouble();
    final positionSeconds =
        (_dragSeconds ?? value.position.inSeconds.toDouble()).clamp(
          0.0,
          durationSeconds <= 0 ? 0.0 : durationSeconds,
        );
    return Stack(
      fit: StackFit.expand,
      children: [
        const IgnorePointer(child: ColoredBox(color: Color(0x33000000))),
        Center(
          child: CupertinoButton(
            onPressed: () => unawaited(_togglePlayPause()),
            child: Icon(
              value.isPlaying
                  ? CupertinoIcons.pause_circle_fill
                  : CupertinoIcons.play_circle_fill,
              size: 64,
              color: CupertinoColors.white,
              semanticLabel: value.isPlaying ? 'Pause' : 'Play',
            ),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 4,
          child: Row(
            children: [
              Text(
                formatVideoDuration(positionSeconds.round()),
                style: const TextStyle(
                  color: CupertinoColors.white,
                  fontSize: 12,
                ),
              ),
              Expanded(
                child: CupertinoSlider(
                  value: durationSeconds <= 0 ? 0 : positionSeconds,
                  max: durationSeconds <= 0 ? 1 : durationSeconds,
                  onChanged: durationSeconds <= 0
                      ? null
                      : (next) => setState(() => _dragSeconds = next),
                  onChangeEnd: durationSeconds <= 0
                      ? null
                      : (next) {
                          setState(() => _dragSeconds = null);
                          unawaited(
                            _controller?.seekTo(
                                  Duration(seconds: next.round()),
                                ) ??
                                Future<void>.value(),
                          );
                          _scheduleHideControls();
                        },
                ),
              ),
              Text(
                formatVideoDuration(value.duration.inSeconds),
                style: const TextStyle(
                  color: CupertinoColors.white,
                  fontSize: 12,
                ),
              ),
              CupertinoButton(
                padding: const EdgeInsets.only(left: 4),
                onPressed: () => unawaited(_setFullscreen(!_fullscreen)),
                child: Icon(
                  _fullscreen
                      ? CupertinoIcons.fullscreen_exit
                      : CupertinoIcons.fullscreen,
                  color: CupertinoColors.white,
                  semanticLabel: _fullscreen ? 'Exit fullscreen' : 'Fullscreen',
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}


/// Playback failure carrying a per-candidate diagnostic detail,
/// shown small under the error message.
class _VideoLoadException implements Exception {
  const _VideoLoadException(this.detail);

  final String detail;

  @override
  String toString() => detail.isEmpty ? 'Video load failed' : detail;
}
