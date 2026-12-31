import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart' show SpringDescription, SpringSimulation;
import 'package:flutter/widgets.dart';

/// Moves a timeline position with a spring toward a target that may move
/// while it runs: each move retargets the spring from where it is, at the
/// velocity it has.
class SpringScrollActivity extends ScrollActivity {
  SpringScrollActivity(
    ScrollPositionWithSingleContext super.delegate, {
    required SpringDescription spring,
    required double target,
    required double velocity,
    required this.resolveTarget,
  }) : _position = delegate,
       _spring = spring,
       _target = target,
       _tolerance = delegate.physics.toleranceFor(delegate) {
    _controller =
        AnimationController.unbounded(
            value: _position.pixels,
            vsync: _position.context.vsync,
          )
          ..addListener(_tick)
          ..addStatusListener(_handleStatus);
    _retarget(target, velocity: velocity);
  }

  /// A target that moved by less stays.
  static const double _epsilon = 0.5;

  final ScrollPositionWithSingleContext _position;
  final SpringDescription _spring;
  final Tolerance _tolerance;

  /// The live target, read every frame; `null` abandons the move.
  final double? Function() resolveTarget;

  late final AnimationController _controller;
  final Completer<bool> _done = Completer<bool>();
  double _target;
  bool _retargeting = false;

  /// Completes with whether the move arrived, or `false` once interrupted.
  Future<bool> get done => _done.future;

  @override
  bool get shouldIgnorePointer => true;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _controller.velocity;

  /// Follows a layout-time correction of the offset by [delta].
  void shiftBy(double delta) {
    if (delta == 0 || _done.isCompleted) return;
    _retarget(
      _target + delta,
      from: _controller.value + delta,
      velocity: _controller.velocity,
    );
  }

  void _retarget(double target, {double? from, required double velocity}) {
    _target = target;
    _retargeting = true;
    try {
      _controller.animateWith(
        SpringSimulation(
          _spring,
          from ?? _controller.value,
          target,
          velocity,
          tolerance: _tolerance,
        ),
      );
    } finally {
      _retargeting = false;
    }
  }

  double? _clampedTarget() {
    final raw = resolveTarget();
    if (raw == null || !_position.hasContentDimensions) return null;
    return raw
        .clamp(_position.minScrollExtent, _position.maxScrollExtent)
        .toDouble();
  }

  void _tick() {
    if (_retargeting || _done.isCompleted) return;
    final target = _clampedTarget();
    if (target == null) {
      _finish(arrived: false);
      return;
    }
    if ((target - _target).abs() > _epsilon) {
      _retarget(target, velocity: _controller.velocity);
    }
    final next = _controller.value
        .clamp(
          math.min(_position.minScrollExtent, _position.pixels),
          math.max(_position.maxScrollExtent, _position.pixels),
        )
        .toDouble();
    if (next != _position.pixels) delegate.setPixels(next);
  }

  void _handleStatus(AnimationStatus status) {
    if (_retargeting || _done.isCompleted || status.isAnimating) return;
    final target = _clampedTarget();
    if (target == null) {
      _finish(arrived: false);
      return;
    }
    if ((target - _position.pixels).abs() > 1) {
      _retarget(target, from: _position.pixels, velocity: 0);
      return;
    }
    if (target != _position.pixels) delegate.setPixels(target);
    _finish(arrived: true);
  }

  void _finish({required bool arrived}) {
    if (_done.isCompleted) return;
    _done.complete(arrived);
    delegate.goIdle();
  }

  @override
  void dispose() {
    if (!_done.isCompleted) _done.complete(false);
    _controller.dispose();
    super.dispose();
  }
}
