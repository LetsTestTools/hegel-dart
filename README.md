# hegeltest — Property-based testing for Dart, powered by a native fuzzing engine.

[![pub package](https://img.shields.io/pub/v/hegeltest.svg)](https://pub.dev/packages/hegeltest)
[![CI](https://github.com/LetsTestTools/hegel-dart/actions/workflows/ci.yml/badge.svg)](https://github.com/LetsTestTools/hegel-dart/actions/workflows/ci.yml)
[![license](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)

## What is property-based testing?

Instead of writing individual test cases, you describe properties that should hold for all inputs. `hegeltest` generates random inputs, finds failures, and automatically shrinks them to the minimal counterexample. This allows you to find edge cases you might never have thought to write tests for.

## Quick Start

Add `hegeltest` to your `pubspec.yaml` under `dev_dependencies`:

```yaml
dev_dependencies:
  hegeltest: ^0.12.0
  test: ^1.25.0
```

Then, write your property-based test:

```dart
import 'package:hegeltest/hegeltest.dart';
import 'package:test/test.dart';

void main() {
  hegelTest('reverse is involutory', (tc) {
    // Provide a label to make counterexample output clearer on failure
    final xs = tc.draw(lists(integers()), label: 'original list');
    expect(xs.reversed.toList().reversed.toList(), equals(xs));
  });
}
```

## Available Generators

*(If you only need generators, you can use the sub-path import: `import 'package:hegeltest/generators.dart';`)*

| Category | Generators |
|----------|------------|
| Primitives | `integers()`, `doubles()`, `booleans()`, `bigIntegers()` |
| Text | `text()`, `fromRegex()`, `emails()`, `urls()`, `domains()`, `uuids()` |
| Collections | `lists()`, `sets()`, `maps()` |
| Combinators | `oneOf()`, `nullable()`, `sampled()`, `frequency()`, `tuples2/3/4()`, `recursive()`, `deferred()` |
| Temporal | `dates()`, `times()`, `dateTimes()`, `durations()` |
| Network | `ipv4Addresses()`, `ipv6Addresses()` |
| Bytes | `bytes()` |

## Composing Generators

You can build complex generators using combinators like `map()`, `flatMap()`, `where()`, and `Generator.composite()`:

```dart
final evenIntegers = integers().where((i) => i.isEven);
final stringLengths = text().map((s) => s.length);
// Or build entirely new types
final userGen = Generator.composite<User>((tc) {
  final name = tc.draw(text(minSize: 1, maxSize: 50));
  final age = tc.draw(integers(min: 0, max: 150));
  return User(name: name, age: age);
});
```

### Weighted Sampling

Pick values or generators based on relative weights:

```dart
// Weighted raw values
final statusGen = sampledWeighted([
  (80, 'active'),
  (15, 'pending'),
  (5, 'suspended'),
]);

// Weighted generators (oneOfWeighted is an alias for frequency)
final numberGen = oneOfWeighted([
  (7, integers(min: 0, max: 100)),
  (3, integers(min: 1000, max: 10000)),
]);
```

### Recursive Data

Generate trees, ASTs, or JSON documents with engine-controlled depth and leaf budgets using `recursive()`, or express mutually recursive grammars lazily with `deferred()`:

```dart
final jsonGen = recursive<Object?>(
  oneOf<Object?>([
    sampled<Object?>([null]),
    booleans(),
    integers(),
    text(maxSize: 10),
  ]),
  (children) => oneOf<Object?>([
    lists(children, maxSize: 4),
    maps(text(maxSize: 5), children, maxSize: 4),
  ]),
  maxDepth: 6,
  maxLeaves: 50,
);
```

## Preconditions and Filtering

You can filter out invalid inputs using `tc.assume()`. If the condition is false, the current test case is discarded and a new one is generated:

```dart
final a = tc.draw(integers());
tc.assume(a != 0); // discard test cases where a is 0
```

## Optimization Hints

You can guide the engine's fuzzing towards specific edge cases using `tc.target()`. It records a numeric observation that the engine attempts to maximize or minimize. The `label` is required:

```dart
final items = tc.draw(lists(integers()), label: 'items');
tc.target(items.length.toDouble(), label: 'list_length');
```

## Diagnostic Notes

Attach debugging notes during test execution with `tc.note()`. Recorded notes are included in failing counterexample reports and blob replays:

```dart
tc.note('intermediate state: $state');
```

## Collecting Statistics & Coverage

Use `tc.collect()` to track the distribution of generated values across all valid test cases. This helps verify that your generators are producing a balanced variety of inputs:

```dart
hegelTest('reversing twice returns original list', (tc) {
  final items = tc.draw(lists(integers()), label: 'items');

  tc.collect(
    switch (items.length) {
      0 => 'empty',
      < 5 => 'short',
      _ => 'long',
    },
    label: 'length',
  );

  expect(items.reversed.toList().reversed.toList(), equals(items));
}, verbosity: Verbosity.verbose);
```

When run with `verbosity: Verbosity.verbose`, a distribution summary is printed at the end:
```text
Collected statistics:
  length:
    52.0% short
    38.0% long
    10.0% empty
```

If a test case is discarded via `tc.assume()`, its observations are automatically excluded from the statistics.

### Classifying Observations

Use `tc.classify()` to record observations conditionally:

```dart
tc.classify(items.isEmpty, 'empty');
tc.classify(items.length > 50, 'large');
```

### Coverage Assertions

Use `tc.cover()` to assert that a target condition holds across at least a minimum percentage of valid test cases:

```dart
hegelTest('handles empty and non-empty collections', (tc) {
  final items = tc.draw(lists(integers()));

  // Require that at least 10% of test cases exercise the empty list edge case:
  tc.cover(10.0, items.isEmpty, 'empty collections');

  expect(processItems(items).length, equals(items.length));
});
```

If the test completes and the condition held in less than the required percentage of iterations, `hegelTest` fails with an `InsufficientCoverageException`. Coverage is computed exclusively over valid test cases (discarded cases from `tc.assume()` are excluded).

## Stateful Testing

Test stateful systems by generating random sequences of operations and checking invariants after each step. Uses **Swarm Testing** to explore rule subsets and **automatic shrinking** to find minimal counterexamples.

```dart
class StackMachine extends StateMachine {
  final stack = <int>[];
  final model = <int>[];

  @override
  List<StateRule> get rules => [
    StateRule('push', execute: (tc) {
      final val = tc.draw(integers(min: -100, max: 100));
      stack.add(val);
      model.add(val);
    }),
    StateRule('pop',
      precondition: () => stack.isNotEmpty,
      execute: (tc) {
        expect(stack.removeLast(), equals(model.removeLast()));
      },
    ),
  ];

  @override
  List<StateInvariant> get invariants => [
    StateInvariant('size matches', check: (tc) {
      expect(stack.length, equals(model.length));
    }),
  ];
}

void main() {
  hegelStatefulTest('stack behaves like list', () => StackMachine());
}
```

### Pools — tracking values across rules

Use `Pool<T>` to share values between rules (like keys you've inserted into a database):

```dart
class KVStoreMachine extends StateMachine {
  final store = <String, int>{};
  late final Pool<String> keys;

  @override
  void setUp() { keys = createPool<String>(); }

  @override
  List<StateRule> get rules => [
    StateRule('put', execute: (tc) {
      final key = tc.draw(text(minSize: 1, maxSize: 5));
      final val = tc.draw(integers(min: 0, max: 999));
      store[key] = val;
      keys.add(key);                        // track the key
    }),
    StateRule('get',
      precondition: () => keys.isNotEmpty,
      execute: (tc) {
        final key = tc.draw(keys.reusable);  // draw without removing
        expect(store.containsKey(key), isTrue);
      },
    ),
    StateRule('delete',
      precondition: () => keys.isNotEmpty,
      execute: (tc) {
        final key = tc.draw(keys.consumed);  // draw and remove from pool
        store.remove(key);
      },
    ),
  ];
}
```

## Standalone Runner

If you are building custom test runners, integrating with other tools, or just want programmatic access to the fuzzing engine without `package:test` integration, you can use `runHegelTest()`:

```dart
import 'package:hegeltest/hegeltest.dart';

void main() async {
  final result = await runHegelTest((tc) {
    final a = tc.draw(integers());
    if (a < 0) throw Exception('No negatives!');
  });

  print(result.status); // RunStatus.failed
  print(result.testCasesRun);
  
  for (final failure in result.failures) {
    print(failure.message);
    print(failure.reproductionBlob);
  }
}
```

## Configuration


For reusable test configurations, you can use `HegelConfig`:

```dart
final thorough = HegelConfig(testCases: 100000);
hegelTest('check', (tc) { ... }, config: thorough);
```

### Persistent Counterexample Database

By default, `hegeltest` automatically caches discovered failing counterexamples to `.hegel/examples/` (scoped by the test's `description`). On subsequent test runs, known failing examples are replayed **first** on iteration 1 during `Phase.reuse`, providing instant regression feedback before generating fresh random inputs.

To ensure your repository worktree stays clean, `hegeltest` automatically creates a `.gitignore` inside `.hegel/`.

You can configure or disable persistence:
* **Opt-out**: pass `database: false` or set the environment variable `HEGEL_DATABASE=0` to disable disk persistence and replay.
* **Custom storage path**: pass `databasePath: '.custom_db/'` to store examples in an alternative directory.
* **Stable scoping**: pass `databaseKey: 'my_stable_key'` to preserve cache continuity even if a test description changes.

In CI pipelines (e.g. GitHub Actions), cache `.hegel/` to catch regressions from previous runs instantly:
```yaml
- name: Cache Hegel counterexamples
  uses: actions/cache@v4
  with:
    path: .hegel/
    key: hegel-${{ runner.os }}-${{ github.ref_name }}
    restore-keys: hegel-${{ runner.os }}-
```

For CI reproducibility without the database, you can set the `HEGEL_SEED` environment variable. When set, all `hegelTest` calls use this deterministic seed unless explicitly overridden.

### Advanced Configuration

You can fine-tune the engine's behavior using advanced settings:
* `phases`: Control which phases to run — `Phase.explicit`, `Phase.reuse`, `Phase.generate`, `Phase.target`, `Phase.shrink`.
* `verbosity`: Set output detail — `Verbosity.quiet`, `Verbosity.normal`, `Verbosity.verbose`, `Verbosity.debug`.
* `backend`: Choose the randomness source — `Backend.default_`, `Backend.urandom`.
* `suppressHealthChecks`: Disable specific engine health checks like `HealthCheck.tooSlow`, `HealthCheck.filterTooMuch`, `HealthCheck.testCasesTooLarge`, `HealthCheck.largeInitialTestCase`.
* `derandomize`: Avoid randomizing generation if possible.
* `reportMultipleFailures`: Report all failures instead of stopping at the first.

## Per-Iteration Isolation

If your test mutates state, make sure to isolate iterations properly using `setUpEach` and `tearDownEach` instead of the standard `package:test` setup functions. `package:test`'s `setUp` runs once per property, **not** per iteration.

```dart
hegelTest('stateful test', (tc) { ... },
  setUpEach: () => resetState(),
  tearDownEach: () => cleanupState(),
);
```

## Reproducing Failures

When a test fails, `hegeltest` provides a reproducible blob. You can use it to deterministically replay the exact failing scenario:

```dart
hegelTest('flaky test', (tc) { ... }, 
  reproduce: 'ABcdef123...', 
);
```

## Flutter

For Flutter apps, use [`hegeltest_flutter`](https://pub.dev/packages/hegeltest_flutter):

```yaml
dev_dependencies:
  hegeltest_flutter: ^0.11.0
```

```dart
import 'package:hegeltest_flutter/hegeltest_flutter.dart';

void main() {
  hegelFlutterTest('addition is commutative', (tc) {
    final a = tc.draw(integers());
    final b = tc.draw(integers());
    expect(a + b, equals(b + a));
  });

  hegelFlutterStatefulTest('stack works', () => StackMachine());
}
```

## Performance & Benchmarks

`hegeltest` pairs high-level Dart generator abstractions with a high-throughput native Rust engine via C-FFI:

* **Throughput**: >250,000 property iterations per second on integer draws; >90,000,000 raw choice steps/sec.
* **Shrinking**: Automated byte-level binary shrinking reduces complex failing inputs down to minimal counterexamples in under 60ms.
* **Persistent Cache**: Replaying known failing counterexamples from `.hegel/` on iteration 1 takes ~0.28ms (over 3,400 replays/second).

You can run the benchmark suite locally:

```bash
dart run benchmark/run_benchmarks.dart
# Or output markdown / json:
dart run benchmark/run_benchmarks.dart --format=markdown
dart run benchmark/run_benchmarks.dart --format=json
```

## Platform Support

| Platform | Architecture | Status |
|---|---|---|
| macOS | Apple Silicon (arm64) | ✅ Bundled |
| macOS | Intel (x64) | 🔜 Coming |
| Linux | x64 | ✅ Bundled |
| Linux | arm64 | ✅ Bundled |
| Windows | x64 | ✅ Bundled |
| Windows | arm64 | ✅ Bundled |

All bundled binaries are verified via SHA256 at build time and ABI version check at runtime.

To supply a custom binary on unsupported platforms, configure `hooks.user_defines.hegeltest.libhegel_path` in your `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    hegeltest:
      libhegel_path: /path/to/libhegel.so
```

## Version Policy

| Branch | Dart SDK | Status |
|---|---|---|
| `hegeltest ^0.12.0` | `>=3.10.0` | **Active** — all new features |
| `hegeltest ^0.4.0` | `>=3.4.0` | **Maintenance** — security fixes only |

## CI/CD Notes

hegeltest uses Dart's [Build Hooks](https://dart.dev/tools/hooks) to register native binaries. The build hook runs automatically during `dart test` and `flutter test` — no extra CI configuration needed. No network access is required (binaries are bundled in the package).

## License

This package is licensed under the MIT license.
