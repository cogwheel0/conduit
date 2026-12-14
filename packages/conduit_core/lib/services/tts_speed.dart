/// The speech speeds offered, as multiples of the voice's own pace.
const List<double> ttsSpeedPresets = [
  0.25,
  0.5,
  0.75,
  1.0,
  1.25,
  1.5,
  1.75,
  2.0,
];

/// The offered speed nearest [speed], the faster one when two are as near.
double nearestTtsSpeed(double speed) => ttsSpeedPresets.reduce(
  (best, next) => (next - speed).abs() <= (best - speed).abs() ? next : best,
);

/// The speed for the device engine [rate] an older install saved, where 0.5
/// was the voice's own pace; the voice's own pace when none was saved.
double ttsSpeedFromLegacyRate(double? rate) =>
    rate == null ? 1.0 : nearestTtsSpeed(rate * 2);
