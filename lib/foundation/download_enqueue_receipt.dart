enum DownloadEnqueueStatus { added, supplemented, existing }

class DownloadEnqueueReceipt {
  const DownloadEnqueueReceipt(this.status, {this.added = 0, this.skipped = 0});
  final DownloadEnqueueStatus status;
  final int added, skipped;
  String get message => switch (status) {
        DownloadEnqueueStatus.existing => '已下载或已在下载队列中',
        DownloadEnqueueStatus.supplemented =>
          skipped > 0 ? '已补入 $added 章，$skipped 章已存在' : '已补入 $added 章到下载队列',
        DownloadEnqueueStatus.added =>
          skipped > 0 ? '已加入 $added 章到下载队列，$skipped 章已存在' : '已加入下载队列',
      };
}
