import 'dart:math' as math;
import 'dart:ui';

typedef _Lab = ({double l, double a, double b});

_Lab _lab(Color color) {
  double linear(double v) => v <= .04045 ? v / 12.92 : math.pow((v + .055) / 1.055, 2.4).toDouble();
  final r = linear(color.r), g = linear(color.g), b = linear(color.b);
  double root(double value) => math.pow(value, 1 / 3).toDouble();
  final l = root(.4122214708 * r + .5363325363 * g + .0514459929 * b);
  final m = root(.2119034982 * r + .6806995451 * g + .1073969566 * b);
  final s = root(.0883024619 * r + .2817188376 * g + .6299787005 * b);
  return (
    l: .2104542553 * l + .793617785 * m - .0040720468 * s,
    a: 1.9779984951 * l - 2.428592205 * m + .4505937099 * s,
    b: .0259040371 * l + .7827717662 * m - .808675766 * s,
  );
}

Color _rgb(double lightness, double a, double b) {
  double cube(double x) => x * x * x;
  final l = cube(lightness + .3963377774 * a + .2158037573 * b);
  final m = cube(lightness - .1055613458 * a - .0638541728 * b);
  final s = cube(lightness - .0894841775 * a - 1.291485548 * b);
  int channel(double v) => (255 * (v <= .0031308 ? 12.92 * v : 1.055 * math.pow(v, 1 / 2.4) - .055)).round().clamp(0, 255);
  return Color.fromARGB(255,
    channel(4.0767416621 * l - 3.3077115913 * m + .2309699292 * s),
    channel(-1.2684380046 * l + 2.6097574011 * m - .3413193965 * s),
    channel(-.0041960863 * l - .7034186147 * m + 1.707614701 * s),
  );
}

Color mixLab(Color from, Color to, double fraction) {
  final x = _lab(from), y = _lab(to);
  double mix(double a, double b) => a + (b - a) * fraction;
  return _rgb(mix(x.l, y.l), mix(x.a, y.a), mix(x.b, y.b));
}

Color limitLuminance(Color color, double low, double high) {
  final value = color.computeLuminance();
  if (value >= low && value <= high) return color;
  final lighten = value < low;
  final start = _lab(color);
  final end = lighten ? 1.0 : 0.0;
  var left = 0.0, right = 1.0;
  var result = _rgb(end, 0, 0);
  for (var i = 0; i < 14; i++) {
    final t = (left + right) / 2;
    final candidate = _rgb(start.l + (end - start.l) * t, start.a * (1 - t), start.b * (1 - t));
    final level = candidate.computeLuminance();
    if (lighten ? level < low : level > high) {
      left = t;
    } else {
      result = candidate;
      right = t;
    }
  }
  return result;
}
