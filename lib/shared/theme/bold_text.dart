import 'package:flutter/painting.dart';

/// [weight] as the system's Bold Text setting asks for it: regular text turns
/// bold, and what was already heavier turns heavier still, so that emphasis
/// and headings keep standing out.
FontWeight boldTextWeight(FontWeight? weight, {required bool boldText}) {
  final base = weight ?? FontWeight.w400;
  if (!boldText) return base;
  return base.value >= FontWeight.w600.value
      ? FontWeight.w900
      : FontWeight.w700;
}

/// Flutter applies Bold Text only to the outermost style of a `Text`: a span
/// that names its own weight, and every `RichText`, has to ask for it.
extension BoldTextStyle on TextStyle {
  /// Apply once: a style already mapped would turn heavier again.
  TextStyle withBoldText(bool boldText) => boldText
      ? copyWith(fontWeight: boldTextWeight(fontWeight, boldText: true))
      : this;
}
