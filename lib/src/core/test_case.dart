import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../ffi/hegel_bindings.g.dart';
import '../ffi/string_helpers.dart';
import '../generators/generator.dart';
import 'exceptions.dart';

/// Shared lifecycle state between the runner and all test cases
/// (primary + clones) created during a single run.
///
/// The runner sets [isAlive] to `false` before freeing the native
/// context, which prevents both zombie usage AND the GC finalizer
/// from touching freed memory.
@internal
class RunLifecycle {
  bool isAlive = true;

  /// Native string generator handles allocated during this run, keyed by
  /// generator configuration. Freed by `HegelRunner` before freeing the context.
  final Map<Object, Pointer<hegel_string_generator_t>> stringGeneratorCache =
      {};
}

/// Resource handle for GC-based cleanup of cloned test cases.
class _OwnedTestCaseResource {
  final Pointer<hegel_context_t> ctx;
  final Pointer<hegel_test_case_t> handle;
  final RunLifecycle lifecycle;
  final Map<String, Pointer<Void>>? bufferCache;

  _OwnedTestCaseResource(
    this.ctx,
    this.handle,
    this.lifecycle, [
    this.bufferCache,
  ]);
}

/// GC safety net: if a cloned TestCase is collected without dispose(),
/// the native handle is freed automatically — but only if the run is
/// still alive (i.e. the context hasn't been freed yet).
final Finalizer<_OwnedTestCaseResource> _testCaseFinalizer = Finalizer((res) {
  if (res.lifecycle.isAlive) {
    stderr.writeln(
      '[hegeltest] Warning: A cloned TestCase was not disposed. '
      'Call dispose() explicitly to ensure deterministic cleanup. '
      'GC-triggered disposal may cause non-deterministic behavior.',
    );
    // Free the clone's private buffer cache.
    if (res.bufferCache != null) {
      for (final ptr in res.bufferCache!.values) {
        calloc.free(ptr);
      }
      res.bufferCache!.clear();
    }
    hegel_test_case_free(res.ctx, res.handle);
  }
  // If the run has ended, ctx is already freed — skip to avoid UAF.
});

/// A wrapper around a Hegel test case handle.
///
/// Cloned test cases (from [clone]) own their handle and MUST be
/// disposed via [dispose] when no longer needed. A GC finalizer
/// provides a safety net but should not be relied upon.
///
/// All methods throw [StateError] if called after the run completes,
/// after [invalidate], or after [dispose].
class TestCase {
  final Pointer<hegel_context_t> _ctx;
  final Pointer<hegel_test_case_t> _handle;
  final bool _isOwned;
  final RunLifecycle _lifecycle;
  bool _isDisposed = false;

  /// Shared buffer cache — owned by the runner, survives across iterations.
  /// Cloned test cases get their own private cache.
  final Map<String, Pointer<Void>> _bufferCache;

  /// Get or allocate a reusable native buffer by a string key.
  ///
  /// This avoids per-draw calloc/free overhead. Buffers are
  /// freed by the runner at end-of-run (for primary test cases)
  /// or by dispose() (for clones).
  @internal
  Pointer<T> reuseBuffer<T extends NativeType>(
    String key,
    Pointer<T> Function() allocate,
  ) {
    _checkNotDisposed();
    final existing = _bufferCache[key];
    if (existing != null) return existing.cast<T>();
    final ptr = allocate();
    _bufferCache[key] = ptr.cast<Void>();
    return ptr;
  }

  /// Get or create a cached native string generator handle for this run.
  ///
  /// Handles are stored on [RunLifecycle] and freed by `HegelRunner`
  /// before the native context is freed.
  @internal
  Pointer<hegel_string_generator_t> cacheStringGenerator(
    Object key,
    Pointer<hegel_string_generator_t> Function() build,
  ) {
    _checkNotDisposed();
    final existing = _lifecycle.stringGeneratorCache[key];
    if (existing != null && existing != nullptr) return existing;
    final ptr = build();
    _lifecycle.stringGeneratorCache[key] = ptr;
    return ptr;
  }

  /// Log of drawn values for counterexample reporting.
  /// Stores raw objects; formatting is deferred until failure.
  final List<(String label, Object? value)> _drawLog = [];

  /// Diagnostic notes recorded via [note] during this iteration.
  ///
  /// Shared between the primary test case and any clones created from it so
  /// notes recorded on clones remain visible in failure reports.
  final List<String> _notes;

  /// Creates a test case wrapper.
  ///
  /// This constructor is internal — only `HegelRunner` should
  /// instantiate test cases.
  @internal
  TestCase(
    this._ctx,
    this._handle,
    this._lifecycle, {
    bool isOwned = false,
    Map<String, Pointer<Void>>? bufferCache,
    List<String>? sharedNotes,
  }) : _isOwned = isOwned,
       _bufferCache = bufferCache ?? {},
       _notes = sharedNotes ?? [];

  /// Internal accessors used by generators and stateful runners.
  @internal
  Pointer<hegel_context_t> get ctx {
    _checkNotDisposed();
    return _ctx;
  }

  @internal
  Pointer<hegel_test_case_t> get handle {
    _checkNotDisposed();
    return _handle;
  }

  void _checkNotDisposed() {
    if (_isDisposed || !_lifecycle.isAlive) {
      throw StateError(
        'TestCase used after disposal. Do not capture TestCase '
        'references outside the test body or unawaited Futures.',
      );
    }
  }

  /// Draw a value from the given generator.
  ///
  /// Each draw is recorded in the draw log for counterexample reporting.
  /// Value formatting is deferred until a failure actually occurs to
  /// avoid allocating strings on the ~99.9% passing path.
  T draw<T>(Generator<T> gen, {String? label}) {
    _checkNotDisposed();
    final value = gen.generate(this);
    final drawLabel = label ?? gen.typeName;
    _drawLog.add((drawLabel, value));
    return value;
  }

  /// Record a human-readable diagnostic note on the current test case.
  ///
  /// Notes are buffered by the native engine and surfaced alongside failing
  /// test case outputs in verbose/debug runs and failure reports.
  void note(String message) {
    _checkNotDisposed();
    using((Arena arena) {
      final result = hegel_note(_ctx, _handle, makeHegelString(arena, message));
      if (result != hegel_result_t.HEGEL_OK) {
        throw hegelExceptionWithDetail(
          _ctx,
          'Failed to record note',
          result.value,
        );
      }
      _notes.add(message);
    });
  }

  /// Notes recorded during this test case iteration via [note].
  @internal
  List<String> get notes => List.unmodifiable(_notes);

  /// The recorded draws for this test case iteration, formatted for display.
  ///
  /// Used by the runner to include counterexample values in failure messages.
  /// Formatting happens here (on failure) instead of in draw() (on every call).
  @internal
  List<(String, String)> get drawLog =>
      _drawLog.map((e) => (e.$1, _formatValue(e.$2))).toList(growable: false);

  /// Reset the draw log and any staged observations for the next iteration.
  @internal
  void resetDrawLog() {
    _drawLog.clear();
    _notes.clear();
    _stagedObservations.clear();
    _spanDepth = 0;
  }

  /// Snapshot current draw log, note, staged observation, and coverage target
  /// state so a speculative draw attempt (such as a retried `recursive()`
  /// attempt) can roll back any Dart-side state recorded before unwinding.
  @internal
  Object saveLogCheckpoint() {
    final obsLengths = _stagedObservations.isEmpty
        ? null
        : {for (final e in _stagedObservations.entries) e.key: e.value.length};
    final coverageTargets = _coverageTargets.isEmpty
        ? null
        : Map<String, double>.of(_coverageTargets);
    return (_drawLog.length, _notes.length, obsLengths, coverageTargets);
  }

  /// Restore draw log, note, staged observation, and coverage target state
  /// saved by [saveLogCheckpoint].
  @internal
  void restoreLogCheckpoint(Object checkpoint) {
    final (drawLogLen, notesLen, obsLengths, coverageTargets) =
        checkpoint as (int, int, Map<String, int>?, Map<String, double>?);
    if (_drawLog.length > drawLogLen) {
      _drawLog.length = drawLogLen;
    }
    if (_notes.length > notesLen) {
      _notes.length = notesLen;
    }
    if (obsLengths == null) {
      _stagedObservations.clear();
    } else {
      _stagedObservations.removeWhere((k, _) => !obsLengths.containsKey(k));
      for (final e in obsLengths.entries) {
        final list = _stagedObservations[e.key];
        if (list != null && list.length > e.value) {
          list.length = e.value;
        }
      }
    }
    if (coverageTargets == null) {
      _coverageTargets.clear();
    } else {
      _coverageTargets
        ..clear()
        ..addAll(coverageTargets);
    }
  }

  static String _formatValue(Object? value) {
    String s;
    try {
      s = value.toString();
    } catch (_) {
      s = '<value: toString() threw>';
    }
    if (s.length <= 200) return s;
    final truncated = String.fromCharCodes(s.runes.take(200));
    return '$truncated...';
  }

  /// Staged observations for the current iteration, keyed by label.
  final Map<String, List<String>> _stagedObservations = {};

  /// Record an observation to tally input distribution statistics.
  ///
  /// Observations are grouped by [label] (defaulting to empty string).
  /// If the current test iteration is discarded (e.g. via [assume]),
  /// observations recorded during that iteration are automatically discarded.
  void collect(Object? observation, {String label = ''}) {
    _checkNotDisposed();
    final str = observation.toString();
    _stagedObservations.putIfAbsent(label, () => []).add(str);
  }

  /// Records [observation] in observation statistics if [condition] is true.
  ///
  /// This is the QuickCheck/Hypothesis `classify` combinator.
  void classify(bool condition, Object? observation, {String label = ''}) {
    if (condition) {
      collect(observation, label: label);
    }
  }

  final Map<String, double> _coverageTargets = {};

  /// Asserts that a [condition] holds in at least [minPercentage]% of successful test cases.
  ///
  /// If the property run completes and the condition was satisfied in less than
  /// [minPercentage]% of iterations, the test fails with [InsufficientCoverageException].
  void cover(double minPercentage, bool condition, String label) {
    _checkNotDisposed();
    if (minPercentage.isNaN || minPercentage <= 0.0 || minPercentage > 100.0) {
      throw ArgumentError.value(
        minPercentage,
        'minPercentage',
        'must be between 0.0 (exclusive) and 100.0 (inclusive)',
      );
    }
    _coverageTargets[label] = minPercentage;
    if (condition) {
      final covered = _stagedObservations.putIfAbsent(
        '__hegel_coverage__',
        () => [],
      );
      if (!covered.contains(label)) {
        covered.add(label);
      }
    }
  }

  /// Registered coverage targets (label -> minPercentage).
  @internal
  Map<String, double> get coverageTargets => _coverageTargets;

  /// Take and clear all staged observations for the current iteration.
  @internal
  Map<String, List<String>> takeStagedObservations() {
    if (_stagedObservations.isEmpty) return const {};
    final result = Map<String, List<String>>.from(_stagedObservations);
    _stagedObservations.clear();
    return result;
  }

  /// Discard any staged observations (e.g. on assumption violation).
  @internal
  void clearStagedObservations() {
    _stagedObservations.clear();
  }

  /// Assume a condition holds. If it doesn't, this test case is discarded.
  void assume(bool condition) {
    if (!condition) {
      throw const HegelAssumptionViolated();
    }
  }

  /// Record a numeric observation for the engine's targeting phase.
  void target(double value, {required String label}) {
    _checkNotDisposed();
    if (!value.isFinite) {
      throw ArgumentError.value(value, 'value', 'must be finite');
    }
    if (label.contains('\x00')) {
      throw ArgumentError.value(label, 'label', 'must not contain null bytes');
    }
    using((Arena arena) {
      final result = hegel_target(
        _ctx,
        _handle,
        value,
        makeHegelString(arena, label),
      );
      if (result.value != hegel_result_t.HEGEL_OK.value) {
        throw StateError('Failed to record target: ${result.value}');
      }
    });
  }

  /// Clone this test case onto an independent stream.
  ///
  /// The caller is responsible for calling [dispose] on the returned
  /// test case to free native memory. A GC finalizer provides a safety
  /// net, but timely disposal is strongly recommended.
  @internal
  TestCase clone() {
    _checkNotDisposed();
    return using((Arena arena) {
      final outTestCase = arena<Pointer<hegel_test_case_t>>();
      final result = hegel_test_case_clone(_ctx, _handle, outTestCase);
      if (result.value != hegel_result_t.HEGEL_OK.value) {
        throw StateError('Failed to clone test case: ${result.value}');
      }
      final cloned = TestCase(
        _ctx,
        outTestCase.value,
        _lifecycle,
        isOwned: true,
        sharedNotes: _notes,
      );
      // Attach GC finalizer as safety net.
      final resource = _OwnedTestCaseResource(
        _ctx,
        outTestCase.value,
        _lifecycle,
        cloned._bufferCache,
      );
      _testCaseFinalizer.attach(cloned, resource, detach: cloned);
      return cloned;
    });
  }

  /// Free this test case's native handle.
  ///
  /// Only valid for cloned test cases. The runner manages the lifecycle
  /// of primary test cases.
  @internal
  void dispose() {
    if (_isDisposed) return; // idempotent
    // Free clone's own buffer cache to prevent FFI memory leaks.
    if (_isOwned) {
      _freeBufferCache();
    }
    if (_isOwned && _lifecycle.isAlive) {
      _testCaseFinalizer.detach(this);
      hegel_test_case_free(_ctx, _handle);
    }
    _isDisposed = true;
  }

  /// Mark this test case as no longer usable.
  ///
  /// Called by the runner after each test case completes to prevent
  /// zombie usage from captured closures.
  void invalidate() {
    _drawLog.clear();
    if (!_isOwned) {
      _notes.clear();
    }
    _isDisposed = true;
    // NOTE: buffer cache is NOT freed here — it's owned by the runner
    // and shared across iterations for performance.
  }

  /// Free all native buffers in the cache.
  void _freeBufferCache() {
    for (final ptr in _bufferCache.values) {
      calloc.free(ptr);
    }
    _bufferCache.clear();
  }

  /// Matches `libhegel`'s `MAX_DEPTH` span nesting cap so endless recursive
  /// generators (e.g. an unguarded `deferred()`) reject the test case cleanly
  /// instead of overflowing the Dart call stack.
  static const int _maxSpanDepth = 1000;

  int _spanDepth = 0;

  /// Number of currently open spans tracked on this test case.
  @internal
  int get openSpanDepth => _spanDepth;

  /// Reset tracked open span depth after the native engine closes spans
  /// above [depth] (for example, during a discarded `recursive()` attempt).
  @internal
  void resetOpenSpansTo(int depth) {
    if (_spanDepth > depth) {
      _spanDepth = depth;
    }
  }

  /// Open a labeled span around a group of draws.
  @internal
  void startSpan(int label) {
    _checkNotDisposed();
    if (_spanDepth >= _maxSpanDepth) {
      throw const HegelAssumptionViolated();
    }
    final result = hegel_start_span(_ctx, _handle, label);
    if (result == hegel_result_t.HEGEL_E_STOP_TEST) {
      throw const HegelStopTest();
    }
    if (result == hegel_result_t.HEGEL_E_ASSUME) {
      throw const HegelAssumptionViolated();
    }
    if (result.value != hegel_result_t.HEGEL_OK.value) {
      throw StateError('Failed to start span: ${result.value}');
    }
    _spanDepth++;
  }

  /// Close the most-recently opened span.
  @internal
  void stopSpan({bool discard = false}) {
    _checkNotDisposed();
    final result = hegel_stop_span(_ctx, _handle, discard);
    if (result.value != hegel_result_t.HEGEL_OK.value) {
      throw StateError('Failed to stop span: ${result.value}');
    }
    if (_spanDepth > 0) {
      _spanDepth--;
    }
  }

  /// Close a span safely in a `finally` block.
  ///
  /// Only swallows [StateError] when [hadError] is `true`,
  /// meaning an exception is already propagating. On the happy
  /// path ([hadError] = `false`), errors bubble up normally so
  /// span mismatches and engine corruption are never hidden.
  @internal
  void safeStopSpan({bool discard = false, bool hadError = true}) {
    if (hadError) {
      try {
        stopSpan(discard: discard);
      } on StateError {
        if (_spanDepth > 0) {
          _spanDepth--;
        }
        // Engine in terminal state — swallow to avoid masking.
      }
    } else {
      stopSpan(discard: discard);
    }
  }
}
