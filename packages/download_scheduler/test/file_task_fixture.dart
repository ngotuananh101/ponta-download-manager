import 'package:download_core/download_core.dart';
import 'package:download_limiter/download_limiter.dart';
import 'package:download_scheduler/download_scheduler.dart';
import 'package:download_storage/download_storage.dart';
import 'package:download_transport/download_transport.dart';
import 'package:path/path.dart' as p;

PublishDownload publishFileSink(FileChunkSink sink) =>
    ({required expectedLength, required beforePublish, afterPublish}) async {
      await sink.finish(expectedLength: expectedLength,
          beforePublish: beforePublish, afterPublish: afterPublish);
    };

DownloadTaskFactory fileTaskFactory(DownloadTransport transport, {
  BandwidthLimiter? limiter,
}) => (job) async {
    final sink = job.resumeExisting
        ? await FileChunkSink.openExisting(
            partialPath: job.partialPath ??
                p.join(job.directory, '${job.fileName}.partial'),
            filePath: p.join(job.directory, job.fileName),
            overwrite: job.overwrite,
          )
        : await FileChunkSink.create(
            directory: job.directory,
            fileName: job.fileName,
            partialPath: job.partialPath,
            overwrite: job.overwrite,
          );
    final task = DownloadTask(
      transport: transport,
      sink: sink,
      url: Uri.parse(job.url),
      id: job.id,
      maxConnections: job.maxConnections,
      limiter: limiter,
      priority: job.priority,
      resumeFrom: job.resumeFrom,
      resumeETag: job.resumeETag,
      resumeFinalUrl: job.resumeFinalUrl,
      cookie: job.cookie,
      referrer: job.referrer,
    );
    return ScheduledTask(task, sink, publish: publishFileSink(sink));
};
