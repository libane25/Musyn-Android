import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:musyn/services/download_transfer.dart';
import 'package:musyn/services/logger_service.dart';
import 'package:musyn/services/video_download_service.dart';
import 'package:musyn/theme/app_themes.dart';
import 'package:musyn/utilities/flutter_toast.dart';

/// Download options sheet for a YouTube video: pick a video quality
/// (MP4/WebM, saved under Videos) or audio only (M4A/WebM, saved as a
/// song under Downloaded Songs). Options are resolved when the sheet
/// opens (spinner while loading); tapping one starts the download and
/// closes the sheet, progress shows on the row/player.
Future<void> showVideoDownloadSheet(
  BuildContext context, {
  required MusynVideo video,
}) {
  HapticFeedback.selectionClick();
  final service = VideoDownloadService.instance;
  final pageContext = context;
  return showCupertinoModalPopup<void>(
    context: context,
    builder: (sheetContext) {
      final isDark = isAppDarkMode(sheetContext);
      return Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        decoration: BoxDecoration(
          color: musynElevatedSurface(isDark),
          borderRadius: BorderRadius.circular(20),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Download',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  video.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    color: CupertinoColors.secondaryLabel.resolveFrom(
                      sheetContext,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                FutureBuilder<List<VideoDownloadOption>>(
                  future: service.downloadOptions(video),
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 28),
                        child: Center(
                          child: CupertinoActivityIndicator(radius: 14),
                        ),
                      );
                    }
                    final options = snapshot.data ?? const [];
                    if (snapshot.hasError || options.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Text(
                          'No downloadable streams found for this video.',
                          style: TextStyle(
                            fontSize: 14,
                            color: CupertinoColors.secondaryLabel.resolveFrom(
                              context,
                            ),
                          ),
                        ),
                      );
                    }
                    // Cap the list: best few video qualities + audio.
                    final shown = <VideoDownloadOption>[
                      ...options.where((o) => !o.isAudio).take(4),
                      ...options.where((o) => o.isAudio).take(2),
                    ];
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final option in shown)
                          _optionRow(pageContext, sheetContext, video, option),
                      ],
                    );
                  },
                ),
                CupertinoButton(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  onPressed: () => Navigator.pop(sheetContext),
                  child: const Text('Cancel'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

Widget _optionRow(
  BuildContext pageContext,
  BuildContext sheetContext,
  MusynVideo video,
  VideoDownloadOption option,
) {
  final service = VideoDownloadService.instance;
  final alreadySaved = service.isDownloaded(video.id, kind: option.kind);
  return CupertinoButton(
    padding: const EdgeInsets.symmetric(vertical: 10),
    onPressed: alreadySaved
        ? null
        : () {
            Navigator.pop(sheetContext);
            unawaited(_startDownload(pageContext, video, option));
          },
    child: Row(
      children: [
        Icon(
          option.isAudio
              ? CupertinoIcons.music_note
              : CupertinoIcons.play_rectangle,
          size: 22,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            alreadySaved
                ? (option.isAudio
                      ? '${option.label} · Saved in Downloaded Songs'
                      : '${option.label} · Saved')
                : (option.isAudio
                      ? '${option.label} · saves to Downloaded Songs'
                      : option.label),
            style: TextStyle(
              fontSize: 16,
              color: CupertinoColors.label.resolveFrom(sheetContext),
            ),
          ),
        ),
        const Icon(CupertinoIcons.arrow_down_circle, size: 20),
      ],
    ),
  );
}

Future<void> _startDownload(
  BuildContext context,
  MusynVideo video,
  VideoDownloadOption option,
) async {
  try {
    await VideoDownloadService.instance.download(video, option: option);
    if (context.mounted) {
      showToast(
        context,
        option.isAudio
            ? 'Saved to Downloaded Songs'
            : 'Video saved for offline',
        icon: CupertinoIcons.arrow_down_circle_fill,
      );
    }
  } on DownloadCancelled {
    if (context.mounted) showToast(context, 'Download cancelled');
  } catch (error, stackTrace) {
    logger.log(
      'Download failed for ${video.id} (${option.label})',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      showToast(
        context,
        'Download failed',
        icon: CupertinoIcons.exclamationmark_circle,
      );
    }
  }
}
