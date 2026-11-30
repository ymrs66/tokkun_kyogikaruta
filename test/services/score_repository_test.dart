// test/services/score_repository_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tokkun_kyogikaruta/domain/practice_record.dart';
import 'package:tokkun_kyogikaruta/domain/rank_policy.dart';
import 'package:tokkun_kyogikaruta/services/score_repository.dart';

/// メモリ上の保存先。failKeys に含まれるキーの書き込みは失敗する。
class MemStore implements KeyValueStore {
  final Map<String, Object> data = {};
  final Set<String> failKeys = {};
  @override
  Object? get(String key) => data[key];
  Future<bool> _set(String k, Object v) async {
    if (failKeys.contains(k)) return false;
    data[k] = v;
    return true;
  }

  @override
  Future<bool> setString(String key, String value) => _set(key, value);
  @override
  Future<bool> setInt(String key, int value) => _set(key, value);
  @override
  Future<bool> setDouble(String key, double value) => _set(key, value);
  @override
  Future<bool> remove(String key) async {
    if (failKeys.contains(key)) return false;
    data.remove(key);
    return true;
  }

  @override
  Set<String> get keys => data.keys.toSet();
}

int _seq = 0;
PracticeRecord rec({
  Rank rank = Rank.B,
  int accuracy = 90,
  int? avgMs = 2000,
  int karafuda = 0,
  bool reference = false,
  String? session,
}) =>
    PracticeRecord(
      rank: rank,
      accuracy: accuracy,
      avgMs: avgMs,
      successCount: accuracy ~/ 10,
      deduction: 0,
      totalQuestions: 10,
      karafudaPercent: karafuda,
      otetsukiPenalty: false,
      timingVersion: 2,
      isReference: reference,
      sessionId: session ?? 's${_seq++}',
      playedAt: DateTime(2026, 11, 27),
    );

void main() {
  late MemStore store;
  late ScoreRepository repo;
  setUp(() {
    store = MemStore();
    repo = ScoreRepository(store);
  });

  group('既存ユーザーとの互換', () {
    test('既存キーだけのユーザー：旧計測の最高記録として読める', () {
      store.data.addAll(
          {'bestRank': 'A', 'bestAccuracy': 95, 'bestAvgSec': 1.0});
      final b = repo.loadBest(RecordCategory.normal)!;
      expect(b.rank, Rank.A);
      expect(b.accuracy, 95);
      expect(b.avgMs, 1000);
      expect(b.isLegacyTiming, isTrue);
      expect(repo.loadBest(RecordCategory.karafuda), isNull);
    });

    test('下回る結果では既存の記録（既存キー）を書き換えない', () async {
      store.data.addAll(
          {'bestRank': 'A', 'bestAccuracy': 95, 'bestAvgSec': 1.0});
      final o = await repo.save(rec(rank: Rank.B));
      expect(o.bestUpdated, isFalse);
      expect(store.data['bestRank'], 'A');
      expect(store.data['bestAvgSec'], 1.0);
      expect(store.data.containsKey(ScoreRepository.keyBestNormal), isFalse);
      expect(repo.loadLast()!.rank, Rank.B); // 前回の結果は保存
    });

    test('旧計測の記録との比較は +0.5秒（同ランク・同正答率）', () async {
      store.data.addAll(
          {'bestRank': 'S', 'bestAccuracy': 100, 'bestAvgSec': 1.0});
      // 旧 1.0秒 → 比較値 1.5秒。新 1.5秒は同じ → 更新しない
      expect((await repo.save(rec(rank: Rank.S, accuracy: 100, avgMs: 1500)))
          .bestUpdated, isFalse);
      // 新 1.499秒 → 更新
      expect((await repo.save(rec(rank: Rank.S, accuracy: 100, avgMs: 1499)))
          .bestUpdated, isTrue);
      expect(store.data['bestAvgSec'], 1.499);
    });

    test('上回る結果では JSON と既存キーの両方を同じ値に更新', () async {
      store.data.addAll(
          {'bestRank': 'C', 'bestAccuracy': 80, 'bestAvgSec': 3.0});
      final o = await repo.save(rec(rank: Rank.A, accuracy: 95, avgMs: 1800));
      expect(o.bestUpdated, isTrue);
      expect(o.previousBest!.rank, Rank.C);
      expect(store.data['bestRank'], 'A');
      expect(store.data['bestAccuracy'], 95);
      expect(store.data['bestAvgSec'], 1.8);
      expect(repo.loadBest(RecordCategory.normal)!.avgMs, 1800);
    });

    test('ギャラリー・設定のキーには触れない', () async {
      store.data.addAll({
        'galleryOwnedIds': ['8'],
        'settings.v1.soundOn': false,
      });
      await repo.save(rec());
      expect(store.data['galleryOwnedIds'], ['8']);
      expect(store.data['settings.v1.soundOn'], false);
    });
  });

  group('空札なし／空札ありの分離', () {
    test('空札ありの記録は別キー。既存キーは変えない', () async {
      final o = await repo.save(rec(rank: Rank.S, accuracy: 100, karafuda: 30));
      expect(o.bestUpdated, isTrue);
      expect(repo.loadBest(RecordCategory.karafuda)!.rank, Rank.S);
      expect(repo.loadBest(RecordCategory.normal), isNull);
      expect(store.data.containsKey('bestRank'), isFalse);
    });
  });

  group('参考記録・重複', () {
    test('参考記録は最高記録を更新しないが、前回の結果には残る', () async {
      final o = await repo.save(rec(rank: Rank.S, accuracy: 100, reference: true));
      expect(o.bestUpdated, isFalse);
      expect(repo.loadBest(RecordCategory.normal), isNull);
      expect(repo.loadLast()!.isReference, isTrue);
    });

    test('同じ練習（sessionId）は二重に保存しない', () async {
      final r = rec(rank: Rank.C, accuracy: 80, session: 'same');
      expect((await repo.save(r)).duplicate, isFalse);
      final again = await repo.save(rec(rank: Rank.S, accuracy: 100, session: 'same'));
      expect(again.duplicate, isTrue);
      expect(repo.loadBest(RecordCategory.normal)!.rank, Rank.C);
    });
  });

  group('平均なし', () {
    test('平均なし（正解0回）は 0秒として比べない', () async {
      await repo.save(rec(rank: Rank.D, accuracy: 30, avgMs: 9000));
      final o = await repo.save(rec(rank: Rank.D, accuracy: 30, avgMs: null));
      expect(o.bestUpdated, isFalse);
      expect(repo.loadBest(RecordCategory.normal)!.avgMs, 9000);
    });
    test('平均なしの最高記録は既存キーに 0.0 を書くが、読み戻しは平均なし', () async {
      await repo.save(rec(rank: Rank.D, accuracy: 0, avgMs: null));
      expect(store.data['bestAvgSec'], 0.0);
      expect(repo.loadBest(RecordCategory.normal)!.avgMs, isNull);
    });
  });

  group('異常系', () {
    test('JSON が壊れていたら既存キーにフォールバック', () {
      store.data.addAll({
        ScoreRepository.keyBestNormal: '{broken',
        'bestRank': 'B',
        'bestAccuracy': 90,
        'bestAvgSec': 2.0,
      });
      expect(repo.loadBest(RecordCategory.normal)!.rank, Rank.B);
    });

    test('JSON の値が不正（範囲外）でもフォールバック', () {
      final bad = rec(rank: Rank.S).toJson()..['accuracy'] = 999;
      store.data.addAll({
        ScoreRepository.keyBestNormal: jsonEncode(bad),
        'bestRank': 'C',
        'bestAccuracy': 80,
        'bestAvgSec': 3.0,
      });
      expect(repo.loadBest(RecordCategory.normal)!.rank, Rank.C);
    });

    test('最高記録の書き込みに失敗しても既存の記録は残る', () async {
      await repo.save(rec(rank: Rank.B));
      store.failKeys.add(ScoreRepository.keyBestNormal);
      final o = await repo.save(rec(rank: Rank.S, accuracy: 100, avgMs: 1000));
      expect(o.failed, isTrue);
      expect(o.bestUpdated, isFalse);
      expect(repo.loadBest(RecordCategory.normal)!.rank, Rank.B);
      expect(store.data['bestRank'], 'B'); // 既存キーも書き換えない
    });
  });

  test('成績のキー一覧に新旧の両方が含まれる（Phase 3 のリセット用）', () {
    expect(ScoreRepository.allScoreKeys,
        containsAll(['bestRank', 'bestAccuracy', 'bestAvgSec',
          'record.v2.best.normal', 'record.v2.best.karafuda', 'record.v2.last']));
  });

  group('成績のリセット（Phase 3）', () {
    test('新旧の成績キーと record.v2.* だけを消す', () async {
      store.data.addAll({
        'bestRank': 'A',
        'bestAccuracy': 95,
        'bestAvgSec': 1.9,
        'galleryOwnedIds': ['8'],
        'settings.v1.soundOn': false,
        'record.v2.match.best': 'x', // Phase 4 で増えるキー
      });
      await repo.save(rec(rank: Rank.S, accuracy: 100, avgMs: 1000));
      await repo.save(rec(rank: Rank.B, karafuda: 30));
      expect(await repo.resetScores(), isTrue);
      expect(store.data.keys.toSet(), {'galleryOwnedIds', 'settings.v1.soundOn'});
      expect(repo.loadBest(RecordCategory.normal), isNull);
      expect(repo.loadBest(RecordCategory.karafuda), isNull);
      expect(repo.loadLast(), isNull);
    });

    test('削除に失敗したキーがあれば false（ほかのキーは消す）', () async {
      store.data.addAll({'bestRank': 'A', 'bestAccuracy': 95});
      store.failKeys.add('bestRank');
      expect(await repo.resetScores(), isFalse);
      expect(store.data.containsKey('bestAccuracy'), isFalse);
    });

    test('成績がなくてもエラーにならない', () async {
      expect(await repo.resetScores(), isTrue);
    });
  });

  group('実践練習の記録（Phase 4）', () {
    /// [rank] を省略すると今の基準で判定したランク。指定すると、その値のまま保存する
    /// （旧基準で判定して保存された記録を作るため）。
    PracticeRecord m({
      Rank? rank,
      int accuracy = 92,
      int? avgMs = 2100,
      int karafuda = 30,
      bool reference = false,
      String? session,
    }) =>
        PracticeRecord(
          mode: PracticeMode.match,
          memorizeSec: 60,
          memorizeUsedSec: 42,
          rank: rank ?? calcRank(accuracy, avgMs, mode: PracticeMode.match),
          accuracy: accuracy,
          avgMs: avgMs,
          successCount: 11,
          deduction: 0,
          totalQuestions: 17,
          karafudaPercent: karafuda,
          otetsukiPenalty: true,
          timingVersion: 2,
          isReference: reference,
          sessionId: session ?? 'm${_seq++}',
          playedAt: DateTime(2026, 11, 27),
          counts: const {'sameSide': 2, 'selfTaken': 6},
        );

    test('空札の割合ごとに別キー、反応練習のキー（新旧）には触れない（R1）', () async {
      store.data.addAll({'bestRank': 'A', 'bestAccuracy': 95, 'bestAvgSec': 1.9});
      await repo.save(rec(rank: Rank.C)); // 反応練習の前回
      for (final k in [0, 30, 50]) {
        expect((await repo.save(m(karafuda: k))).bestUpdated, isTrue);
      }
      expect(store.data.keys.toSet(), containsAll([
        'record.v2.match.best.k0', 'record.v2.match.best.k30',
        'record.v2.match.best.k50', 'record.v2.match.last',
      ]));
      expect(store.data['bestRank'], 'A');
      expect(repo.loadBest(RecordCategory.karafuda), isNull);
      expect(repo.loadLast()!.mode, PracticeMode.reaction);
      expect(repo.loadLast()!.rank, Rank.C);
      expect(repo.loadMatchLast()!.mode, PracticeMode.match);
    });

    test('暗記時間（設定・実際）と内訳を保存して読み戻せる', () async {
      await repo.save(m());
      final r = repo.loadMatchBest(30)!;
      expect(r.memorizeSec, 60);
      expect(r.memorizeUsedSec, 42);
      expect(r.counts['sameSide'], 2);
      expect(r.mode, PracticeMode.match);
    });

    test('参考記録は最高記録を更新しないが、前回の結果には残る（R2）', () async {
      final o = await repo.save(m(rank: Rank.S, accuracy: 100, reference: true));
      expect(o.bestUpdated, isFalse);
      expect(repo.loadMatchBest(30), isNull);
      expect(repo.loadMatchLast()!.isReference, isTrue);
    });

    test('下回る結果では最高記録を変えない・同じ練習は二重に保存しない（R5）', () async {
      await repo.save(m(accuracy: 100, avgMs: 1500, session: 'x')); // A
      expect((await repo.save(m(accuracy: 50))).bestUpdated, isFalse);
      expect(repo.loadMatchBest(30)!.rank, Rank.A);
      expect(repo.loadMatchBest(30)!.sessionId, 'x');
      expect((await repo.save(m(accuracy: 0, session: 'y'))).duplicate, isFalse);
      expect((await repo.save(m(accuracy: 0, session: 'y'))).duplicate, isTrue);
    });

    test('mode のない既存の JSON は反応練習として読める（R3）', () {
      final json = rec(rank: Rank.B).toJson()..remove('mode');
      store.data[ScoreRepository.keyBestNormal] = jsonEncode(json);
      expect(repo.loadBest(RecordCategory.normal)!.mode, PracticeMode.reaction);
    });

    test('旧基準で保存した最高記録は、今の基準で再判定して読む（空札の割合ごと・プレイ記録はそのまま）', () {
      // 1.12.0 の基準（S1.5／A2.0／B2.5／C3.5秒）で判定・保存された記録
      final olds = {
        0: m(rank: Rank.S, accuracy: 100, avgMs: 1400, karafuda: 0, session: 'o0'), // 新基準 A
        30: m(rank: Rank.A, accuracy: 96, avgMs: 1900, karafuda: 30, session: 'o30'), // 新基準 B
        50: m(rank: Rank.C, accuracy: 83, avgMs: 3200, karafuda: 50, session: 'o50'), // 新基準 D
      };
      olds.forEach((k, r) => store.data[ScoreRepository.keyMatchBest(k)] = jsonEncode(r.toJson()));
      final raw = {for (final k in olds.keys) k: store.data[ScoreRepository.keyMatchBest(k)]};

      const expected = {0: Rank.A, 30: Rank.B, 50: Rank.D};
      for (final k in olds.keys) {
        final r = repo.loadMatchBest(k)!;
        final o = olds[k]!;
        expect(r.rank, expected[k], reason: '空札 $k%');
        expect(r.rank, calcRank(r.accuracy, r.avgMs, mode: PracticeMode.match));
        // プレイ記録は変えない
        expect(
            [r.accuracy, r.avgMs, r.successCount, r.deduction, r.totalQuestions, r.karafudaPercent,
             r.memorizeSec, r.memorizeUsedSec, r.sessionId, r.playedAt, r.counts, r.mode, r.isReference],
            [o.accuracy, o.avgMs, o.successCount, o.deduction, o.totalQuestions, o.karafudaPercent,
             o.memorizeSec, o.memorizeUsedSec, o.sessionId, o.playedAt, o.counts, o.mode, o.isReference]);
        // 読むだけでは保存値を書き換えない
        expect(store.data[ScoreRepository.keyMatchBest(k)], raw[k]);
      }
    });

    test('新基準でも同じランクの記録・平均なしの記録はそのまま', () {
      store.data[ScoreRepository.keyMatchBest(0)] =
          jsonEncode(m(rank: Rank.B, accuracy: 92, avgMs: 1900, karafuda: 0).toJson());
      store.data[ScoreRepository.keyMatchBest(30)] =
          jsonEncode(m(rank: Rank.D, accuracy: 0, avgMs: null).toJson());
      expect(repo.loadMatchBest(0)!.rank, Rank.B);
      expect(repo.loadMatchBest(30)!.rank, Rank.D);
      expect(repo.loadMatchBest(30)!.avgMs, isNull);
    });

    test('前回の結果も今の基準で再判定する', () {
      store.data[ScoreRepository.keyMatchLast] =
          jsonEncode(m(rank: Rank.S, accuracy: 100, avgMs: 1400, reference: true).toJson());
      final last = repo.loadMatchLast()!;
      expect(last.rank, Rank.A);
      expect(last.isReference, isTrue);
    });

    test('旧基準の記録より取得時間が改善し、新基準で上回れば最高記録を更新する', () async {
      // 旧基準 S（100%・1.4秒）→ 新基準では A
      store.data[ScoreRepository.keyMatchBest(30)] =
          jsonEncode(m(rank: Rank.S, accuracy: 100, avgMs: 1400, session: 'old').toJson());

      // 同じ A で平均が遅い → 更新しない
      var o = await repo.save(m(accuracy: 100, avgMs: 1450, session: 'slow'));
      expect(o.bestUpdated, isFalse);
      expect(o.previousBest!.rank, Rank.A, reason: '比較相手も新基準のランク');
      expect(repo.loadMatchBest(30)!.sessionId, 'old');

      // 同じ A で平均が速い → 更新する（旧基準の S のまま比べると更新されなかった）
      o = await repo.save(m(accuracy: 100, avgMs: 1200, session: 'faster'));
      expect(o.bestUpdated, isTrue);
      expect(repo.loadMatchBest(30)!.sessionId, 'faster');
      expect(repo.loadMatchBest(30)!.rank, Rank.A);

      // 新基準の S → 更新する
      o = await repo.save(m(accuracy: 100, avgMs: 950, session: 'S'));
      expect(o.bestUpdated, isTrue);
      expect(repo.loadMatchBest(30)!.rank, Rank.S);
    });

    test('旧基準の記録より正答率が上がり、新基準で上回れば更新する（他の割合には影響しない）', () async {
      // 旧基準 A（95%・1.9秒）→ 新基準では B
      store.data[ScoreRepository.keyMatchBest(0)] =
          jsonEncode(m(rank: Rank.A, accuracy: 95, avgMs: 1900, karafuda: 0, session: 'old').toJson());
      // 100%・1.9秒（新基準 B）：同じ B で正答率が高い → 更新（旧基準の A のまま比べると更新されなかった）
      final o = await repo.save(m(accuracy: 100, avgMs: 1900, karafuda: 0, session: 'acc'));
      expect(o.bestUpdated, isTrue);
      expect(repo.loadMatchBest(0)!.sessionId, 'acc');
      expect(repo.loadMatchBest(30), isNull);
      expect(repo.loadMatchBest(50), isNull);
    });

    test('反応練習の記録は再判定しない・実践練習の保存で変わらない', () async {
      // 反応練習：保存されたランク A（反応練習の基準で計算し直すと S になる値）
      final reactionBest = rec(rank: Rank.A, accuracy: 100, avgMs: 1400);
      store.data.addAll({
        ScoreRepository.keyBestNormal: jsonEncode(reactionBest.toJson()),
        ScoreRepository.keyLast: jsonEncode(reactionBest.toJson()),
        'bestRank': 'A',
        'bestAccuracy': 100,
        'bestAvgSec': 1.4,
      });
      final before = Map.of(store.data);
      store.data[ScoreRepository.keyMatchBest(30)] =
          jsonEncode(m(rank: Rank.S, accuracy: 100, avgMs: 1400).toJson());
      await repo.save(m(accuracy: 100, avgMs: 1200));
      expect(repo.loadBest(RecordCategory.normal)!.rank, Rank.A);
      expect(repo.loadLast()!.rank, Rank.A);
      for (final k in before.keys) {
        expect(store.data[k], before[k], reason: k);
      }
      expect(reactionBest.rejudged(), same(reactionBest));
    });

    test('再判定・最高記録の更新でギャラリーの獲得済み画像は変わらない', () async {
      store.data.addAll({
        ScoreRepository.keyMatchBest(30):
            jsonEncode(m(rank: Rank.S, accuracy: 100, avgMs: 1400).toJson()),
        'galleryOwnedIds': ['0', '1', '8'],
      });
      repo.loadMatchBest(30);
      repo.loadMatchLast();
      await repo.save(m(accuracy: 100, avgMs: 1200));
      expect(store.data['galleryOwnedIds'], ['0', '1', '8']);
    });

    test('記録がない新規ユーザー：読み込みは null、初回の結果がそのまま最高記録になる', () async {
      for (final k in [0, 30, 50]) {
        expect(repo.loadMatchBest(k), isNull);
      }
      expect(repo.loadMatchLast(), isNull);
      final o = await repo.save(m(accuracy: 100, avgMs: 1810));
      expect(o.bestUpdated, isTrue);
      expect(o.previousBest, isNull);
      expect(repo.loadMatchBest(30)!.rank, Rank.B);
      expect(store.data.keys.where((k) => !k.startsWith('record.v2.match.')), isEmpty);
    });

    test('成績リセットで両モードが消え、ギャラリー・設定は残る（R4）', () async {
      store.data.addAll({'galleryOwnedIds': ['8'], 'settings.v1.match.memorizeSec': 60});
      await repo.save(rec());
      await repo.save(m());
      expect(await repo.resetScores(), isTrue);
      expect(store.data.keys.toSet(), {'galleryOwnedIds', 'settings.v1.match.memorizeSec'});
      expect(repo.loadMatchLast(), isNull);
    });
  });
}
