import 'dart:async';

import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/app/torrent_prompt_coordinator.dart';
import 'package:pdm/core/providers/download_prompt_provider.dart';

const _magnet = 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _other = 'magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
Matcher _error(String code) => isA<DownloadError>().having((e) => e.code, 'code', code);

void main() {
  late DateTime now;
  late TorrentPromptCoordinator coordinator;
  late DownloadPromptSlot slot;
  late List<String> shown;
  late int restores;
  String id(int nonce, {DateTime? issued}) =>
    't1:${(issued ?? now).millisecondsSinceEpoch}:${nonce.toRadixString(16).padLeft(32, '0')}';

  setUp(() {
    now = DateTime.utc(2026, 12, 18);
    slot = DownloadPromptSlot();
    shown = [];
    restores = 0;
    coordinator = TorrentPromptCoordinator(slot, now: () => now);
  });

  void register(Future<void> closed) {
    coordinator.register((magnet) {
      shown.add(magnet);
      return closed;
    }, restore: () { restores++; });
  }

  test('not ready can retry the same offer once the UI accepts it', () async {
    final offer = id(1);
    await expectLater(coordinator.offer(offer, _magnet), throwsA(_error('torrent-not-ready')));
    final closing = Completer<void>();
    register(closing.future);
    await coordinator.offer(offer, _magnet);
    expect(shown, [_magnet]);
    expect(restores, 1);
    expect(closing.isCompleted, isFalse);
    closing.complete();
  });

  test('a lost acknowledgement retries without opening or restoring twice', () async {
    final closing = Completer<void>();
    register(closing.future);
    final offer = id(1);
    await coordinator.offer(offer, _magnet);
    await coordinator.offer(offer, _magnet);
    await expectLater(coordinator.offer(offer, _other), throwsA(_error('invalid-params')));
    await expectLater(coordinator.offer(id(2), _magnet), throwsA(_error('torrent-busy')));
    closing.complete();
    await closing.future;
    await coordinator.offer(offer, _magnet);
    expect(shown, [_magnet]);
    expect(restores, 1);
    slot.tryReserve()!();
  });

  test('manual Add and quit prevent new offers from claiming a prompt', () async {
    register(Future<void>.value());
    final release = slot.tryReserve()!;
    await expectLater(coordinator.offer(id(1), _magnet), throwsA(_error('torrent-busy')));
    release();
    coordinator.close();
    await expectLater(coordinator.offer(id(1), _magnet), throwsA(_error('torrent-unavailable')));
    expect(shown, isEmpty);
    expect(restores, 0);
  });

  test('receipt cache does not evict live IDs or replay expired ones', () async {
    register(Future<void>.value());
    final first = id(0);
    for (var i = 0; i < 64; i++) {
      await coordinator.offer(id(i), _magnet);
    }
    await expectLater(coordinator.offer(id(64), _magnet), throwsA(_error('torrent-busy')));
    await coordinator.offer(first, _magnet);
    expect(shown, hasLength(64));
    now = now.add(const Duration(minutes: 2));
    await expectLater(coordinator.offer(first, _magnet), throwsA(_error('invalid-params')));
    await coordinator.offer(id(64), _magnet);
    expect(shown, hasLength(65));
  });

  test('offers beyond clock skew do not reserve the prompt', () async {
    register(Future<void>.value());
    await expectLater(coordinator.offer(id(1, issued: now.add(const Duration(milliseconds: 5001))), _magnet),
      throwsA(_error('invalid-params')));
    await coordinator.offer(id(1, issued: now.add(const Duration(seconds: 5))), _magnet);
    expect(shown, [_magnet]);
  });

  test('a failed presenter releases the slot without issuing a receipt', () async {
    final unregister = coordinator.register((_) => throw StateError('do not leak'), restore: () {});
    final offer = id(1);
    await expectLater(coordinator.offer(offer, _magnet), throwsA(_error('torrent-not-ready')));
    unregister();
    register(Future<void>.value());
    await coordinator.offer(offer, _magnet);
    expect(shown, [_magnet]);
  });
}
