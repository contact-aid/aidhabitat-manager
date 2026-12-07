import 'package:flutter_test/flutter_test.dart';
import 'package:aid_habitat_app/services/visit_audio_meter.dart';

void main() {
  test('silence displays dots and quiet speech visibly raises the bars', () {
    expect(VisitAudioMeter.barHeight(0), 3.5);
    expect(VisitAudioMeter.barHeight(0.0001), 3.5);
    expect(VisitAudioMeter.barHeight(0.001), 3.5);
    expect(VisitAudioMeter.barHeight(0.01), greaterThan(18));
    expect(VisitAudioMeter.barHeight(0.02), 20);
    expect(VisitAudioMeter.barHeight(double.nan), 3.5);
  });
  test('native meter refresh can run continuously with exactly four bars', () {
    final meter = VisitAudioMeter();
    for (var tick = 0; tick < 1200; tick++) {
      expect(
        () => meter.update({
          'active': true,
          'interrupted': false,
          'level': (tick % 10) / 10,
          'duration': tick / 10,
        }),
        returnsNormally,
      );
      expect(meter.levels, hasLength(4));
    }
    expect(meter.levels, [0.6, 0.7, 0.8, 0.9]);
    expect(meter.duration, 119.9);
    expect(meter.active, isTrue);
    meter.update({
      'active': false,
      'interrupted': true,
      'level': 0,
      'duration': 120,
    });
    expect(meter.active, isFalse);
    expect(meter.interrupted, isTrue);
    meter.reset();
    expect(meter.levels, [0, 0, 0, 0]);
  });

  test('a malformed snapshot cannot be mistaken for a stopped recording', () {
    final meter = VisitAudioMeter();
    meter.update({'active': true, 'level': 0.5, 'duration': 5});
    expect(() => meter.update({}), throwsFormatException);
    expect(meter.active, isTrue);
    expect(
      () => meter.update({'active': true, 'level': double.nan, 'duration': 6}),
      throwsFormatException,
    );
    expect(meter.levels.last, 0.5);
  });
  test('a paused microphone keeps the visit running', () {
    final meter = VisitAudioMeter();
    meter.update({
      'active': true,
      'paused': true,
      'interrupted': true,
      'level': 0,
      'duration': 300,
    });
    expect(meter.active, isTrue);
    expect(meter.paused, isTrue);
    meter.update({
      'active': true,
      'paused': false,
      'level': 0.1,
      'duration': 301,
    });
    expect(meter.paused, isFalse);
    meter.update({'active': true, 'paused': true, 'level': 0, 'duration': 302});
    meter.reset();
    expect(meter.paused, isFalse);
  });
  test('only a deliberate stop under 2 minutes discards the recording', () {
    expect(isTooShortVisitRecording(seconds: 30, interrupted: false), isTrue);
    expect(
      isTooShortVisitRecording(seconds: 119.9, interrupted: false),
      isTrue,
    );
    expect(isTooShortVisitRecording(seconds: 120, interrupted: false), isFalse);
    expect(
      isTooShortVisitRecording(seconds: 5400, interrupted: false),
      isFalse,
    );
    // A capture cut by the iPad may be one piece of a longer visit.
    expect(isTooShortVisitRecording(seconds: 60, interrupted: true), isFalse);
  });
}
