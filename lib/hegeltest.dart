/// Property-based testing for Dart, powered by Hegel's native engine.
///
/// ```dart
/// import 'package:hegeltest/hegeltest.dart';
/// import 'package:test/test.dart';
///
/// void main() {
///   hegelTest('reverse is involutory', (tc) {
///     final xs = tc.draw(lists(integers()));
///     expect(xs.reversed.toList().reversed.toList(), equals(xs));
///   });
/// }
/// ```
library;

export 'src/core/exceptions.dart'
    show
        HegelException,
        HegelStopTest,
        HegelAssumptionViolated,
        HegelTestFailure,
        InsufficientCoverageException;
export 'src/core/result.dart' show RunStatus, RunErrorKind, RunResult, Failure;

// Conditional export: use real implementation on VM, stub on web.
export 'src/core/runner_stub.dart'
    if (dart.library.io) 'src/core/runner.dart'
    show hegelTest, runHegelTest, HegelRunner;

export 'src/ffi/library_loader_stub.dart'
    if (dart.library.io) 'src/ffi/library_loader.dart'
    show ensureHegelLibraryVerified, hegelNativeVersion;

export 'src/core/hegel_settings.dart' show HegelConfig;
export 'src/core/settings.dart' show Phase, Verbosity, Backend, HealthCheck;
export 'src/core/test_case.dart' show TestCase;
export 'src/generators/bytes.dart' show bytes;
export 'src/generators/collections.dart' show lists, sets, maps;
export 'src/generators/combinators.dart'
    show
        sampled,
        sampledWeighted,
        oneOf,
        oneOfWeighted,
        nullable,
        tuples2,
        tuples3,
        tuples4,
        frequency;
export 'src/generators/generator.dart' show Generator;
export 'src/generators/network.dart' show ipv4Addresses, ipv6Addresses;
export 'src/generators/primitives.dart'
    show integers, doubles, booleans, bigIntegers;
export 'src/generators/recursive.dart' show recursive, deferred;
export 'src/generators/temporal.dart' show dates, times, dateTimes, durations;
export 'src/generators/text.dart'
    show text, fromRegex, emails, urls, domains, uuids;
export 'src/stateful/state_machine.dart'
    show StateMachine, StateRule, StateInvariant, Pool;
export 'src/stateful/stateful_runner.dart' show runStateMachine;
export 'src/stateful/stateful_test.dart' show hegelStatefulTest;
