import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart';

import '../core/exceptions.dart';
import '../core/test_case.dart';
import '../ffi/hegel_bindings.g.dart';
import '../ffi/span_labels.dart';
import 'generator.dart';

/// Default maximum nesting depth for [recursive].
const int _defaultMaxDepth = 32;

/// Default maximum number of leaves for [recursive].
const int _defaultMaxLeaves = 100;

/// Unwinds a recursive generation attempt that exceeded its leaf budget back
/// to the [RecursiveGenerator] that opened [recursionAddress].
///
/// Tagging with the native recursion handle address ensures a nested
/// [recursive] call never intercepts an outer scope's retry signal.
final class _LeafBudgetExceeded implements Exception {
  final int recursionAddress;

  const _LeafBudgetExceeded(this.recursionAddress);
}

/// Unwinds a finished recursive generation attempt that the native engine
/// discarded as mispriced (its spans were already closed as discarded by
/// `hegel_recursion_finish`).
final class _AttemptMispriced implements Exception {
  final int recursionAddress;

  const _AttemptMispriced(this.recursionAddress);
}

class _SubtreeGenerator<T> extends Generator<T> {
  final RecursiveGenerator<T> _owner;
  final ffi.Pointer<hegel_recursion_t> _recursion;
  final int _depth;
  bool _active = true;

  _SubtreeGenerator(this._owner, this._recursion, {required int depth})
    : _depth = depth;

  @override
  String get typeName => _owner.typeName;

  @override
  int get spanLabel => _owner.spanLabel;

  @override
  T generate(TestCase tc) {
    if (!_active) {
      throw StateError(
        'Recursive subtree generator used outside its extend() branch. '
        'Do not capture and reuse the children generator after extend() returns.',
      );
    }
    tc.startSpan(spanLabel);
    var success = false;
    var spanClosedByEngine = false;
    try {
      final ctx = tc.ctx;
      final handle = tc.handle;
      final outBranch = tc.reuseBuffer<ffi.Bool>(
        'recursionBranch',
        () => calloc<ffi.Bool>(),
      );
      final branchRes = hegel_recursion_branch(
        ctx,
        handle,
        _recursion,
        _depth,
        outBranch,
      );
      if (branchRes == hegel_result_t.HEGEL_E_STOP_TEST) {
        throw const HegelStopTest();
      }
      if (branchRes == hegel_result_t.HEGEL_E_ASSUME) {
        throw const HegelAssumptionViolated();
      }
      if (branchRes != hegel_result_t.HEGEL_OK) {
        throw hegelExceptionWithDetail(
          ctx,
          'Failed to decide recursive branch',
          branchRes.value,
        );
      }
      final isBranch = outBranch.value;

      final T value;
      if (isBranch) {
        final child = _SubtreeGenerator<T>(
          _owner,
          _recursion,
          depth: _depth + 1,
        );
        try {
          value = _owner._extend(child).generate(tc);
        } finally {
          child._active = false;
        }
      } else {
        final leafRes = hegel_recursion_leaf(ctx, handle, _recursion);
        if (leafRes == hegel_result_t.HEGEL_E_RETRY) {
          throw _LeafBudgetExceeded(_recursion.address);
        }
        if (leafRes == hegel_result_t.HEGEL_E_STOP_TEST) {
          throw const HegelStopTest();
        }
        if (leafRes == hegel_result_t.HEGEL_E_ASSUME) {
          throw const HegelAssumptionViolated();
        }
        if (leafRes != hegel_result_t.HEGEL_OK) {
          throw hegelExceptionWithDetail(
            ctx,
            'Failed to count recursive leaf',
            leafRes.value,
          );
        }
        value = _owner._base.generate(tc);
      }

      if (_depth == 0) {
        final finishRes = hegel_recursion_finish(ctx, handle, _recursion);
        if (finishRes == hegel_result_t.HEGEL_E_RETRY) {
          spanClosedByEngine = true;
          throw _AttemptMispriced(_recursion.address);
        }
        if (finishRes == hegel_result_t.HEGEL_E_STOP_TEST) {
          throw const HegelStopTest();
        }
        if (finishRes == hegel_result_t.HEGEL_E_ASSUME) {
          throw const HegelAssumptionViolated();
        }
        if (finishRes != hegel_result_t.HEGEL_OK) {
          throw hegelExceptionWithDetail(
            ctx,
            'Failed to finish recursive generation',
            finishRes.value,
          );
        }
      }

      success = true;
      return value;
    } finally {
      if (!spanClosedByEngine) {
        tc.safeStopSpan(discard: !success, hadError: !success);
      }
    }
  }
}

/// Engine-guided generator for recursively structured data.
class RecursiveGenerator<T> extends Generator<T> {
  final Generator<T> _base;
  final Generator<T> Function(Generator<T> children) _extend;
  final int maxDepth;
  final int maxLeaves;
  int? _cachedSpanLabel;

  RecursiveGenerator(
    this._base,
    this._extend, {
    this.maxDepth = _defaultMaxDepth,
    this.maxLeaves = _defaultMaxLeaves,
  }) {
    if (maxDepth < 0) {
      throw ArgumentError.value(maxDepth, 'maxDepth', 'must be >= 0');
    }
    if (maxLeaves < 1) {
      throw ArgumentError.value(maxLeaves, 'maxLeaves', 'must be >= 1');
    }
  }

  @override
  int get spanLabel {
    final cached = _cachedSpanLabel;
    if (cached != null) return cached;
    final (label, shouldCache) = SpanLabels.resolveGuard(
      this,
      () => SpanLabels.combine2(SpanLabels.recursive, _base.spanLabel),
    );
    if (shouldCache) _cachedSpanLabel = label;
    return label;
  }

  @override
  T generate(TestCase tc) {
    final ctx = tc.ctx;
    final handle = tc.handle;
    final baseSpanDepth = tc.openSpanDepth;
    final outRecursion = tc.reuseBuffer<ffi.Pointer<hegel_recursion_t>>(
      'recursionPtr',
      () => calloc<ffi.Pointer<hegel_recursion_t>>(),
    );
    final res = hegel_new_recursion(
      ctx,
      handle,
      maxDepth,
      maxLeaves,
      outRecursion,
    );
    if (res == hegel_result_t.HEGEL_E_STOP_TEST) {
      throw const HegelStopTest();
    }
    if (res == hegel_result_t.HEGEL_E_ASSUME) {
      throw const HegelAssumptionViolated();
    }
    if (res != hegel_result_t.HEGEL_OK) {
      throw hegelExceptionWithDetail(
        ctx,
        'Failed to create recursion scope',
        res.value,
      );
    }

    final recursion = outRecursion.value;
    try {
      final checkpoint = tc.saveLogCheckpoint();
      for (;;) {
        try {
          return _SubtreeGenerator<T>(this, recursion, depth: 0).generate(tc);
        } on _LeafBudgetExceeded catch (e) {
          if (e.recursionAddress != recursion.address) rethrow;
          tc.restoreLogCheckpoint(checkpoint);
          final retryRes = hegel_recursion_retry(ctx, handle, recursion);
          tc.resetOpenSpansTo(baseSpanDepth);
          if (retryRes == hegel_result_t.HEGEL_E_STOP_TEST) {
            throw const HegelStopTest();
          }
          if (retryRes == hegel_result_t.HEGEL_E_ASSUME) {
            throw const HegelAssumptionViolated();
          }
          if (retryRes != hegel_result_t.HEGEL_OK) {
            throw hegelExceptionWithDetail(
              ctx,
              'Failed to retry recursive generation',
              retryRes.value,
            );
          }
        } on _AttemptMispriced catch (e) {
          if (e.recursionAddress != recursion.address) rethrow;
          tc.restoreLogCheckpoint(checkpoint);
          tc.resetOpenSpansTo(baseSpanDepth);
        }
      }
    } finally {
      hegel_recursion_free(ctx, recursion);
    }
  }
}

/// Generates recursively structured values such as trees, ASTs, or JSON
/// documents whose leaves come from [base].
///
/// [extend] receives a generator of sub-values (each itself a leaf or a
/// further branch) and returns a generator combining some of them into a
/// compound value. It is invoked afresh for each branch node generated.
///
/// The native engine controls branching probabilities, target sizing, and
/// adaptive repricing so generated sizes span from a single leaf up to
/// [maxDepth] (default `32`; `0` generates only leaves) and [maxLeaves]
/// (default `100`). Attempts exceeding [maxLeaves] are discarded and retried
/// with a lower branching probability; if repeated attempts overrun, the test
/// case is discarded as invalid. Values shrink toward a single leaf.
///
/// Throws an [ArgumentError] if [maxDepth] is negative or [maxLeaves] is less
/// than `1`. For mutually recursive definitions, see [deferred].
///
/// ```dart
/// final jsonGen = recursive<Object?>(
///   oneOf<Object?>([
///     sampled<Object?>([null]),
///     booleans(),
///     integers(),
///     text(maxSize: 10),
///   ]),
///   (children) => oneOf<Object?>([
///     lists(children, maxSize: 4),
///     maps(text(maxSize: 5), children, maxSize: 4),
///   ]),
/// );
/// ```
Generator<T> recursive<T>(
  Generator<T> base,
  Generator<T> Function(Generator<T> children) extend, {
  int maxDepth = _defaultMaxDepth,
  int maxLeaves = _defaultMaxLeaves,
}) {
  return RecursiveGenerator<T>(
    base,
    extend,
    maxDepth: maxDepth,
    maxLeaves: maxLeaves,
  );
}

/// Lazily evaluated generator supporting self-referential and mutually
/// recursive definitions.
class DeferredGenerator<T> extends Generator<T> {
  static const int _maxChainLength = 1000;

  final Generator<T> Function() _definition;
  Generator<T>? _resolved;
  int? _cachedSpanLabel;
  bool _isResolving = false;

  DeferredGenerator(this._definition);

  Generator<T> _resolve() {
    final existing = _resolved;
    if (existing != null) return existing;
    if (_isResolving) {
      throw StateError('Cannot define a deferred generator as itself.');
    }

    final seen = Set<Object>.identity()..add(this);
    final chain = <DeferredGenerator<T>>[this];
    _isResolving = true;
    try {
      var generator = _definition();
      while (generator is DeferredGenerator<T>) {
        final resolved = generator._resolved;
        if (resolved != null) {
          generator = resolved;
          break;
        }
        if (generator._isResolving || !seen.add(generator)) {
          throw StateError('Cannot define a deferred generator as itself.');
        }
        if (chain.length >= _maxChainLength) {
          throw StateError(
            'Deferred generator chain exceeded $_maxChainLength links.',
          );
        }
        chain.add(generator);
        generator._isResolving = true;
        generator = generator._definition();
      }
      for (final node in chain) {
        node._resolved = generator;
      }
      return generator;
    } finally {
      for (final node in chain) {
        node._isResolving = false;
      }
    }
  }

  @override
  int get spanLabel {
    final cached = _cachedSpanLabel;
    if (cached != null) return cached;
    final Generator<T> target;
    try {
      target = _resolve();
    } catch (_) {
      return SpanLabels.deferred;
    }
    final (label, shouldCache) = SpanLabels.resolveGuard(
      this,
      () => target.spanLabel,
    );
    if (shouldCache) _cachedSpanLabel = label;
    return label;
  }

  @override
  T generate(TestCase tc) {
    final target = _resolve();
    tc.startSpan(spanLabel);
    var success = false;
    try {
      final value = target.generate(tc);
      success = true;
      return value;
    } finally {
      tc.safeStopSpan(discard: !success, hadError: !success);
    }
  }
}

/// Returns a generator whose [definition] is evaluated lazily on first use,
/// enabling self-referential and mutually recursive generator graphs.
///
/// The first successful resolution of [definition] (triggered by a draw or
/// span-label lookup) is cached. If [definition] throws during a span-label
/// lookup, `spanLabel` returns the fallback `deferred` label without caching a
/// target so a subsequent draw or lookup can retry. A definition that resolves
/// directly back to itself or exceeds the maximum deferred chain length throws
/// a [StateError] when drawn from. An unguarded definition that recurses
/// unconditionally is cut off by the maximum span-depth limit and rejects the
/// test case.
///
/// For single-type recursive data with engine-controlled sizing and shrinking,
/// prefer [recursive].
///
/// ```dart
/// late final Generator<Object?> tree;
/// tree = deferred<Object?>(
///   () => oneOf<Object?>([
///     integers(min: 0, max: 10),
///     tuples2(tree, tree),
///   ]),
/// );
/// ```
Generator<T> deferred<T>(Generator<T> Function() definition) {
  return DeferredGenerator<T>(definition);
}
