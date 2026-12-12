import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:musyn/screens/video_player_page.dart';
import 'package:musyn/services/download_transfer.dart';
import 'package:musyn/services/logger_service.dart';
import 'package:musyn/services/video_download_service.dart';
import 'package:musyn/theme/app_themes.dart';
import 'package:musyn/utilities/flutter_toast.dart';
import 'package:musyn/widgets/content_state.dart';
import 'package:musyn/widgets/mini_player_bottom_space.dart';
import 'package:musyn/widgets/section_header.dart';

/// YouTube video search + offline video downloads. Music downloads live on
/// their own page; this is the video counterpart.
class VideosPage extends StatefulWidget {
  const VideosPage({super.key});

  @override
  State<VideosPage> createState() => _VideosPageState();
}

class _VideosPageState extends State<VideosPage> {
  final _service = VideoDownloadService.instance;
  final _searchController = TextEditingController();

  List<MusynVideo> _results = const [];
  bool _searching = false;
  bool _searched = false;
  String? _searchError;
  int _searchToken = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_service.load());
  }

  @override
  void dispose() {
    _searchToken++;
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _search(String rawQuery) async {
    final query = rawQuery.trim();
    if (query.isEmpty) return;
    final token = ++_searchToken;
    setState(() {
      _searching = true;
      _searched = true;
      _searchError = null;
    });
    try {
      final results = await _service.searchVideos(query);
      if (!mounted || token != _searchToken) return;
      setState(() {
        _results = results;
        _searching = false;
      });
    } catch (error, stackTrace) {
      logger.log(
        'Video search failed for "$query"',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted || token != _searchToken) return;
      setState(() {
        _searching = false;
        _searchError =
            'Video search failed. Check your connection and '
            'try again.';
      });
    }
  }

  void _openPlayer(MusynVideo video, {DownloadedVideo? downloaded}) {
    unawaited(
      Navigator.of(context).push(
        CupertinoPageRoute<void>(
          builder: (_) => VideoPlayerPage(video: video, downloaded: downloaded),
        ),
      ),
    );
  }

  Future<void> _download(MusynVideo video) async {
    try {
      await _service.download(video);
      if (mounted) {
        showToast(
          context,
          'Video saved for offline',
          icon: CupertinoIcons.arrow_down_circle_fill,
        );
      }
    } on DownloadCancelled {
      if (mounted) showToast(context, 'Download cancelled');
    } catch (error, stackTrace) {
      logger.log(
        'Video download failed for ${video.id}',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        showToast(
          context,
          'Video download failed',
          icon: CupertinoIcons.exclamationmark_circle,
        );
      }
    }
  }

  void _confirmDelete(DownloadedVideo video) {
    unawaited(
      showCupertinoModalPopup<void>(
        context: context,
        builder: (sheet) => CupertinoActionSheet(
          title: Text(
            video.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          message: const Text('Delete this downloaded video?'),
          actions: [
            CupertinoActionSheetAction(
              isDestructiveAction: true,
              onPressed: () {
                Navigator.pop(sheet);
                unawaited(_service.deleteDownloaded(video));
              },
              child: const Text('Delete download'),
            ),
          ],
          cancelButton: CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet),
            child: const Text('Cancel'),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = isAppDarkMode(context);
    return CupertinoPageScaffold(
      backgroundColor: musynCanvas(isDark),
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          CupertinoSliverNavigationBar(
            largeTitle: const Text('Videos'),
            border: null,
            leading: Navigator.canPop(context)
                ? CupertinoNavigationBarBackButton(
                    onPressed: () => Navigator.maybePop(context),
                  )
                : null,
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: CupertinoSearchTextField(
                controller: _searchController,
                placeholder: 'Search YouTube videos',
                onSubmitted: (value) => unawaited(_search(value)),
              ),
            ),
          ),
          if (_searching)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(child: CupertinoActivityIndicator(radius: 14)),
              ),
            )
          else if (_searchError != null)
            SliverToBoxAdapter(
              child: ContentState(
                icon: CupertinoIcons.exclamationmark_triangle,
                title: 'Search failed',
                message: _searchError!,
                actionLabel: 'Try again',
                onAction: () => unawaited(_search(_searchController.text)),
              ),
            )
          else if (_searched && _results.isEmpty)
            const SliverToBoxAdapter(
              child: ContentState(
                icon: CupertinoIcons.play_rectangle,
                title: 'No videos found',
                message: 'Try another search.',
              ),
            )
          else if (_results.isNotEmpty) ...[
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
                child: SectionHeader(title: 'Results'),
              ),
            ),
            SliverList.builder(
              itemCount: _results.length,
              itemBuilder: (_, index) => _resultRow(_results[index]),
            ),
          ],
          SliverToBoxAdapter(
            child: ValueListenableBuilder<List<DownloadedVideo>>(
              valueListenable: _service.downloaded,
              builder: (context, downloaded, _) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 4),
                  child: SectionHeader(
                    title: downloaded.isEmpty
                        ? 'Downloaded videos'
                        : 'Downloaded videos · ${downloaded.length}',
                  ),
                );
              },
            ),
          ),
          SliverToBoxAdapter(
            child: ValueListenableBuilder<List<DownloadedVideo>>(
              valueListenable: _service.downloaded,
              builder: (context, downloaded, _) {
                if (downloaded.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                    child: Text(
                      'Search for a video and tap the download button to '
                      'watch it offline.',
                      style: TextStyle(
                        fontSize: 14,
                        color: CupertinoColors.secondaryLabel.resolveFrom(
                          context,
                        ),
                      ),
                    ),
                  );
                }
                return Column(
                  children: [
                    for (final video in downloaded) _downloadedRow(video),
                  ],
                );
              },
            ),
          ),
          const SliverMiniPlayerBottomSpace(),
        ],
      ),
    );
  }

  Widget _thumbnail(String url, {String? badge}) {
    return Stack(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: CachedNetworkImage(
            imageUrl: url,
            width: 128,
            height: 72,
            fit: BoxFit.cover,
            placeholder: (_, _) => const ColoredBox(
              color: CupertinoColors.systemGrey5,
              child: SizedBox(width: 128, height: 72),
            ),
            errorWidget: (_, _, _) => const ColoredBox(
              color: CupertinoColors.systemGrey5,
              child: SizedBox(
                width: 128,
                height: 72,
                child: Icon(CupertinoIcons.play_rectangle),
              ),
            ),
          ),
        ),
        if (badge != null && badge.isNotEmpty)
          Positioned(
            right: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xCC000000),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                badge,
                style: const TextStyle(
                  color: CupertinoColors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _resultRow(MusynVideo video) {
    return CupertinoButton(
      padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
      onPressed: () => _openPlayer(video),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _thumbnail(
            video.thumbnailUrl,
            badge: video.isLive
                ? 'LIVE'
                : formatVideoDuration(video.durationSeconds),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  video.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: CupertinoColors.label.resolveFrom(context),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  video.author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
                ),
                _downloadStatus(video),
              ],
            ),
          ),
          _downloadAction(video),
        ],
      ),
    );
  }

  Widget _downloadedRow(DownloadedVideo video) {
    return CupertinoButton(
      padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
      onPressed: () => _openPlayer(video.asVideo, downloaded: video),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _thumbnail(
            video.thumbnailUrl,
            badge: formatVideoDuration(video.durationSeconds),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  video.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: CupertinoColors.label.resolveFrom(context),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  [
                    if (video.author.isNotEmpty) video.author,
                    formatVideoBytes(video.sizeBytes),
                    if (video.qualityLabel.isNotEmpty) video.qualityLabel,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
                ),
              ],
            ),
          ),
          CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () => _confirmDelete(video),
            child: const Icon(
              CupertinoIcons.trash,
              semanticLabel: 'Delete downloaded video',
            ),
          ),
        ],
      ),
    );
  }

  Widget _downloadStatus(MusynVideo video) {
    return ValueListenableBuilder<Map<String, VideoDownloadState>>(
      valueListenable: _service.activeDownloads,
      builder: (context, active, _) {
        final state = active[video.id];
        if (state == null) return const SizedBox.shrink();
        final progress = state.progress;
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                state.cancelling
                    ? 'Cancelling…'
                    : progress == null
                    ? 'Downloading… ${formatVideoBytes(state.receivedBytes)}'
                    : 'Downloading… ${(progress * 100).floor()}%',
                style: TextStyle(
                  fontSize: 12,
                  color: CupertinoColors.secondaryLabel.resolveFrom(context),
                ),
              ),
              if (progress != null) ...[
                const SizedBox(height: 4),
                SizedBox(
                  height: 2,
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: progress,
                    child: ColoredBox(
                      color: CupertinoTheme.of(context).primaryColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _downloadAction(MusynVideo video) {
    return ValueListenableBuilder<Map<String, VideoDownloadState>>(
      valueListenable: _service.activeDownloads,
      builder: (context, active, _) {
        return ValueListenableBuilder<List<DownloadedVideo>>(
          valueListenable: _service.downloaded,
          builder: (context, downloaded, _) {
            final isSaved = downloaded.any((v) => v.id == video.id);
            final state = active[video.id];
            return CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: state != null
                  ? () => _service.cancelDownload(video.id)
                  : isSaved
                  ? null
                  : () => unawaited(_download(video)),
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
}
