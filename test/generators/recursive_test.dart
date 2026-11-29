import 'package:hegeltest/generators.dart' as gens;
import 'package:hegeltest/hegeltest.dart';
import 'package:hegeltest/src/ffi/span_labels.dart';
import 'package:test/test.dart';

int _countLeaves(Object? tree) {
  if (tree is List) {
    var total = 0;
    for (final child in tree) {
      total += _countLeaves(child);
    }
    return total;
  }
  return 1;
}

int _treeDepth(Object? tree) {
  if (tree is List) {
    var deepest = 0;
    for (final child in tree) {
      final d = _treeDepth(child);
      if (d > deepest) deepest = d;
    }
    return 1 + deepest;
  }
  return 0;
}

bool _containsLeafAtLeast(Object? tree, int threshold) {
  if (tree is List) {
    return tree.any((child) => _containsLeafAtLeast(child, threshold));
  }
  return tree is int && tree >= threshold;
}

sealed class _BinTree {
  const _BinTree();
  int get depth;
  int get leaves;
}

final class _Leaf extends _BinTree {
  final int value;
  const _Leaf(this.value);

  @override
  int get depth => 0;

  @override
  int get leaves => 1;

  @override
  String toString() => 'Leaf($value)';
}

final class _Branch extends _BinTree {
  final _BinTree left;
  final _BinTree right;
  const _Branch(this.left, this.right);

  @override
  int get depth {
    final l = left.depth;
    final r = right.depth;
    return 1 + (l > r ? l : r);
  }

  @override
  int get leaves => left.leaves + right.leaves;

  @override
  String toString() => 'Branch($left, $right)';
}

sealed class _Expr {
  const _Expr();
}

final class _Lit extends _Expr {
  final int value;
  const _Lit(this.value);
}

final class _Paren extends _Expr {
  final _Expr inner;
  const _Paren(this.inner);
}

final class _Add extends _Expr {
  final _Expr left;
  final _Expr right;
  const _Add(this.left, this.right);
}

Generator<Object> _listTrees({int maxDepth = 32, int maxLeaves = 100}) {
  return recursive<Object>(
    integers(min: 0, max: 100),
    (children) => lists(children, minSize: 1, maxSize: 4),
    maxDepth: maxDepth,
    maxLeaves: maxLeaves,
  );
}

void main() {
  setUpAll(() {
    ensureHegelLibraryVerified();
  });

  group('recursive()', () {
    test('is exported from both hegeltest.dart and generators.dart', () {
      expect(identical(recursive, gens.recursive), isTrue);
      expect(identical(deferred, gens.deferred), isTrue);
    });

    test('validates maxDepth and maxLeaves eagerly', () {
      expect(
        () => _listTrees(maxDepth: -1),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'maxDepth')),
      );
      expect(
        () => _listTrees(maxLeaves: 0),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'maxLeaves'),
        ),
      );
      expect(
        () => _listTrees(maxLeaves: -5),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'maxLeaves'),
        ),
      );
      expect(() => _listTrees(maxDepth: 0, maxLeaves: 1), returnsNormally);
    });

    test('generates trees within maxDepth and maxLeaves limits', () async {
      var branchedCount = 0;
      final res = await runHegelTest(
        (tc) {
          final tree = tc.draw(_listTrees(maxDepth: 3, maxLeaves: 8));
          expect(_countLeaves(tree), lessThanOrEqualTo(8));
          expect(_treeDepth(tree), lessThanOrEqualTo(3));
          if (tree is List) branchedCount++;
        },
        seed: 42,
        testCases: 200,
        database: false,
      );

      expect(res.status, equals(RunStatus.passed));
      expect(branchedCount, greaterThan(0));
    });

    test(
      'maxDepth: 0 generates only leaves and never invokes extend',
      () async {
        var extendCalls = 0;
        final gen = recursive<int>(integers(min: 1, max: 50), (children) {
          extendCalls++;
          return children;
        }, maxDepth: 0);

        final res = await runHegelTest(
          (tc) {
            final v = tc.draw(gen);
            expect(v, inInclusiveRange(1, 50));
          },
          seed: 42,
          testCases: 40,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(extendCalls, equals(0));
      },
    );

    test(
      'unary branch function is repriced rather than stuck at leaves',
      () async {
        final chains = recursive<Object>(
          sampled<Object>([0]),
          (children) => children.map<Object>((c) => <Object>[c]),
        );
        var deepest = 0;

        final res = await runHegelTest(
          (tc) {
            final chain = tc.draw(chains);
            final d = _treeDepth(chain);
            if (d > deepest) deepest = d;
          },
          seed: 42,
          testCases: 200,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(deepest, greaterThan(3));
      },
    );

    test(
      'handles leaf-budget retries and mispriced retries inside lists()',
      () async {
        // Wide branching with a tight leaf budget triggers leaf-budget retries;
        // unary chains trigger mispriced-finish retries. Wrapping both in lists()
        // ensures enclosing outer spans are never prematurely closed on retry.
        final tightTrees = recursive<Object>(
          integers(min: 0, max: 10),
          (children) => lists(children, minSize: 2, maxSize: 4),
          maxDepth: 5,
          maxLeaves: 4,
        );
        final unaryChains = recursive<Object>(
          sampled<Object>([0]),
          (children) => children.map<Object>((c) => <Object>[c]),
          maxDepth: 10,
          maxLeaves: 15,
        );

        final res = await runHegelTest(
          (tc) {
            final forest = tc.draw(lists(tightTrees, minSize: 1, maxSize: 4));
            for (final tree in forest) {
              expect(_countLeaves(tree), lessThanOrEqualTo(4));
              expect(_treeDepth(tree), lessThanOrEqualTo(5));
            }
            final chains = tc.draw(lists(unaryChains, minSize: 1, maxSize: 3));
            for (final chain in chains) {
              expect(_treeDepth(chain), lessThanOrEqualTo(10));
            }
          },
          seed: 42,
          testCases: 150,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
      },
    );

    test('nested recursive() does not intercept outer scope retries', () async {
      final nested = recursive<Object>(
        sampled<Object>([1]),
        (outerChildren) => recursive<Object>(
          outerChildren,
          (innerChildren) => lists(innerChildren, minSize: 2, maxSize: 3),
        ),
        maxLeaves: 3,
      );

      final res = await runHegelTest(
        (tc) {
          final value = tc.draw(nested);
          expect(_countLeaves(value), greaterThanOrEqualTo(1));
        },
        seed: 42,
        testCases: 150,
        database: false,
      );

      expect(res.status, equals(RunStatus.passed));
    });

    test('shrinks always-failing tree to a single minimal leaf', () async {
      Object? lastFailing;
      final res = await runHegelTest(
        (tc) {
          final tree = tc.draw(_listTrees());
          lastFailing = tree;
          fail('always fails');
        },
        seed: 42,
        testCases: 200,
        database: false,
      );

      expect(res.status, equals(RunStatus.failed));
      expect(lastFailing, equals(0));
    });

    test(
      'shrinks multi-leaf failure to minimal 2-leaf branch [0, 0]',
      () async {
        Object? lastFailing;
        final res = await runHegelTest(
          (tc) {
            final tree = tc.draw(_listTrees());
            if (_countLeaves(tree) >= 2) {
              lastFailing = tree;
              fail('too many leaves');
            }
          },
          seed: 42,
          testCases: 500,
          database: false,
        );

        expect(res.status, equals(RunStatus.failed));
        expect(lastFailing, equals([0, 0]));
      },
    );

    test(
      'shrinks deep leaf failure down to single minimal failing leaf',
      () async {
        Object? lastFailing;
        final res = await runHegelTest(
          (tc) {
            final tree = tc.draw(_listTrees());
            if (_containsLeafAtLeast(tree, 50)) {
              lastFailing = tree;
              fail('leaf >= 50');
            }
          },
          seed: 42,
          testCases: 500,
          database: false,
        );

        expect(res.status, equals(RunStatus.failed));
        expect(lastFailing, equals(50));
      },
    );

    test(
      'binary tree with Generator.composite shrinks to minimal branch',
      () async {
        final binTreeGen = recursive<_BinTree>(
          integers(min: 0, max: 100).map(_Leaf.new),
          (children) => Generator.composite<_BinTree>((tc) {
            final left = tc.draw(children);
            final right = tc.draw(children);
            return _Branch(left, right);
          }),
          maxDepth: 4,
        );

        _BinTree? minimal;
        final res = await runHegelTest(
          (tc) {
            final tree = tc.draw(binTreeGen);
            if (tree.depth > 0) {
              minimal = tree;
              fail('branched');
            }
          },
          seed: 42,
          testCases: 200,
          database: false,
        );

        expect(res.status, equals(RunStatus.failed));
        expect(minimal, isA<_Branch>());
        final branch = minimal! as _Branch;
        expect(branch.depth, equals(1));
        expect(branch.leaves, equals(2));
        expect((branch.left as _Leaf).value, equals(0));
        expect((branch.right as _Leaf).value, equals(0));
      },
    );

    test(
      'rolls back composite notes, observations, and coverage targets on discarded retry attempts',
      () async {
        var totalBranchAttempts = 0;
        var acceptedBranchCount = 0;
        var retriedSuccessfulDraws = 0;

        final gen = recursive<Object>(
          integers(min: 0, max: 5),
          (children) => Generator.composite<Object>((tc) {
            totalBranchAttempts++;
            tc.note('branch');
            tc.collect('branch', label: 'rec_branch');
            final a = tc.draw(children);
            final b = tc.draw(children);
            return <Object>[a, b];
          }),
          maxDepth: 5,
          maxLeaves: 3,
        );

        int countBranches(Object node) {
          if (node is List<Object>) {
            return 1 + node.fold<int>(0, (sum, c) => sum + countBranches(c));
          }
          return 0;
        }

        final res = await runHegelTest(
          (tc) {
            final attemptsBefore = totalBranchAttempts;
            final tree = tc.draw(gen);
            final drawAttempts = totalBranchAttempts - attemptsBefore;
            final branches = countBranches(tree);
            if (drawAttempts > branches) {
              retriedSuccessfulDraws++;
            }
            acceptedBranchCount += branches;
            // Only notes from the accepted attempt should remain on tc.
            expect(tc.notes.length, equals(branches));
          },
          seed: 42,
          testCases: 150,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        // Confirm at least one successful draw retried internally before succeeding.
        expect(retriedSuccessfulDraws, greaterThan(0));
        // Confirm rolled-back observations didn't inflate total statistics.
        expect(
          res.statistics['rec_branch']?['branch'] ?? 0,
          equals(acceptedBranchCount),
        );
      },
    );

    test(
      'rolls back coverage targets added only during discarded recursive retries while keeping prior targets',
      () async {
        var attemptIndex = 0;
        var retriedSuccesses = 0;

        final gen = recursive<Object>(
          integers(min: 0, max: 5),
          (children) => Generator.composite<Object>((tc) {
            attemptIndex++;
            // Register a 100%-required failing target BEFORE drawing children
            // that exceed maxLeaves: 2; retry rollback must remove it so it
            // does not fail the run when the retry settles on a leaf.
            tc.cover(100.0, false, 'discarded_only_target');
            final a = tc.draw(children);
            final b = tc.draw(children);
            final c = tc.draw(children);
            return <Object>[a, b, c];
          }),
          maxDepth: 5,
          maxLeaves: 2,
        );

        final res = await runHegelTest(
          (tc) {
            tc.cover(100.0, true, 'prior_target');
            final before = attemptIndex;
            final tree = tc.draw(gen);
            // With maxLeaves: 2 and ternary branches (3 children), any branch
            // attempt always exceeds maxLeaves and must retry until a leaf.
            expect(tree, isA<int>());
            if (attemptIndex > before) {
              retriedSuccesses++;
            }
            expect(tc.coverageTargets.containsKey('prior_target'), isTrue);
            expect(
              tc.coverageTargets.containsKey('discarded_only_target'),
              isFalse,
            );
          },
          seed: 42,
          testCases: 80,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(retriedSuccesses, greaterThan(0));
      },
    );

    test(
      'rejects drawing a captured subtree generator after its extend() branch ends',
      () async {
        Generator<Object>? escapedChild;
        final gen = recursive<Object>(
          integers(min: 0, max: 5),
          (children) {
            escapedChild ??= children;
            return lists(children, minSize: 1, maxSize: 2);
          },
          maxDepth: 3,
          maxLeaves: 8,
        );

        var testedEscaped = false;
        final res = await runHegelTest(
          (tc) {
            tc.draw(gen);
            final captured = escapedChild;
            if (captured != null) {
              expect(
                () => tc.draw(captured),
                throwsA(
                  isA<StateError>().having(
                    (e) => e.message,
                    'message',
                    contains('outside its extend() branch'),
                  ),
                ),
              );
              testedEscaped = true;
            }
          },
          seed: 42,
          testCases: 50,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(testedEscaped, isTrue);
      },
    );

    test(
      'generates heterogeneous JSON-like values and works with where()',
      () async {
        final jsonGen = recursive<Object?>(
          oneOf<Object?>([
            sampled<Object?>([null]),
            booleans(),
            integers(min: -100, max: 100),
            text(maxSize: 8),
          ]),
          (children) => oneOf<Object?>([
            lists(children, maxSize: 3),
            maps(text(maxSize: 4), children, maxSize: 3),
          ]),
          maxDepth: 4,
          maxLeaves: 20,
        );

        final res = await runHegelTest(
          (tc) {
            final value = tc.draw(jsonGen);
            expect(
              value,
              anyOf(
                isNull,
                isA<bool>(),
                isA<int>(),
                isA<String>(),
                isA<List>(),
                isA<Map>(),
              ),
            );
            final filtered = tc.draw(
              _listTrees(maxLeaves: 4).where((t) => _countLeaves(t) <= 4),
            );
            expect(_countLeaves(filtered), lessThanOrEqualTo(4));
          },
          seed: 42,
          testCases: 100,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
      },
    );
  });

  group('deferred()', () {
    test(
      'defines a self-referential generator and generates nested values',
      () async {
        late final Generator<Object?> tree;
        tree = deferred<Object?>(
          () => oneOf<Object?>([
            sampled<Object?>([null]),
            tuples2(tree, tree),
          ]),
        );

        var pairCount = 0;
        final res = await runHegelTest(
          (tc) {
            final node = tc.draw(tree);
            if (node != null) {
              expect(node, isA<(Object?, Object?)>());
              pairCount++;
            }
          },
          seed: 42,
          testCases: 100,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(pairCount, greaterThan(0));
      },
    );

    test('shrinks self-referential deferred failure to minimal pair', () async {
      late final Generator<Object?> tree;
      tree = deferred<Object?>(
        () => oneOf<Object?>([
          sampled<Object?>([null]),
          tuples2(tree, tree),
        ]),
      );

      Object? lastFailing;
      final res = await runHegelTest(
        (tc) {
          final node = tc.draw(tree);
          if (node != null) {
            lastFailing = node;
            fail('non-null node');
          }
        },
        seed: 42,
        testCases: 200,
        database: false,
      );

      expect(res.status, equals(RunStatus.failed));
      expect(lastFailing, equals((null, null)));
    });

    test(
      'handles re-entrant spanLabel inspection inside definition cleanly',
      () async {
        late final Generator<int> reentrant;
        var observedLabel = 0;
        reentrant = deferred<int>(() {
          observedLabel = reentrant.spanLabel;
          return integers(min: 1, max: 5);
        });

        final res = await runHegelTest(
          (tc) {
            expect(tc.draw(reentrant), inInclusiveRange(1, 5));
          },
          seed: 42,
          testCases: 10,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(observedLabel, equals(SpanLabels.deferred));
        expect(reentrant.spanLabel, equals(integers().spanLabel));
      },
    );

    test('supports mutually recursive generator definitions', () async {
      late final Generator<_Expr> expr;
      late final Generator<_Expr> paren;
      late final Generator<_Expr> add;
      expr = deferred<_Expr>(
        () => frequency<_Expr>([
          (4, integers(min: 0, max: 10).map(_Lit.new)),
          (1, paren),
          (1, add),
        ]),
      );
      paren = deferred<_Expr>(() => expr.map(_Paren.new));
      add = deferred<_Expr>(
        () => tuples2(expr, expr).map((p) => _Add(p.$1, p.$2)),
      );

      var sawParen = false;
      var sawAdd = false;

      final res = await runHegelTest(
        (tc) {
          final e = tc.draw(expr);
          if (e is _Paren) sawParen = true;
          if (e is _Add) sawAdd = true;
        },
        seed: 42,
        testCases: 150,
        database: false,
      );

      expect(res.status, equals(RunStatus.passed));
      expect(sawParen, isTrue);
      expect(sawAdd, isTrue);
    });

    test(
      'evaluates definition lazily once and resolves chained deferreds',
      () async {
        var innerCalls = 0;
        var outerCalls = 0;

        final inner = deferred<int>(() {
          innerCalls++;
          return integers(min: 10, max: 19);
        });
        final outer = deferred<int>(() {
          outerCalls++;
          return inner;
        });

        expect(innerCalls, equals(0));
        expect(outerCalls, equals(0));

        final res = await runHegelTest(
          (tc) {
            expect(tc.draw(outer), inInclusiveRange(10, 19));
            expect(tc.draw(inner), inInclusiveRange(10, 19));
          },
          seed: 42,
          testCases: 20,
          database: false,
        );

        expect(res.status, equals(RunStatus.passed));
        expect(innerCalls, equals(1));
        expect(outerCalls, equals(1));
      },
    );

    test(
      'throws StateError when resolving directly or mutually to itself',
      () async {
        late final Generator<int> selfLoop;
        selfLoop = deferred<int>(() => selfLoop);
        expect(selfLoop.spanLabel, equals(SpanLabels.deferred));

        final resSelf = await runHegelTest(
          (tc) {
            tc.draw(selfLoop);
          },
          seed: 42,
          testCases: 1,
          database: false,
        );
        expect(resSelf.status, equals(RunStatus.failed));
        expect(
          resSelf.failures.first.message,
          contains('Cannot define a deferred generator as itself'),
        );

        late final Generator<int> a;
        late final Generator<int> b;
        a = deferred<int>(() => b);
        b = deferred<int>(() => a);
        expect(a.spanLabel, equals(SpanLabels.deferred));

        final resMutual = await runHegelTest(
          (tc) {
            tc.draw(a);
          },
          seed: 42,
          testCases: 1,
          database: false,
        );
        expect(resMutual.status, equals(RunStatus.failed));
        expect(
          resMutual.failures.first.message,
          contains('Cannot define a deferred generator as itself'),
        );
      },
    );

    test('draws normally beneath 200 levels of nested structure', () async {
      Generator<Object> nested = deferred<Object>(
        () => integers(min: 0, max: 9),
      );
      for (var i = 0; i < 200; i++) {
        final prev = nested;
        nested = tuples2(prev, booleans());
      }

      var completed = 0;
      final res = await runHegelTest(
        (tc) {
          tc.draw(nested);
          completed++;
        },
        seed: 42,
        testCases: 5,
        database: false,
      );

      expect(res.status, equals(RunStatus.passed));
      expect(completed, equals(5));
    });

    test(
      'unguarded infinite recursion rejects test cases cleanly instead of overflowing stack',
      () async {
        late final Generator<Object> endlessTuple;
        endlessTuple = deferred<Object>(
          () => tuples2(endlessTuple, integers()),
        );
        var tupleAssumes = 0;
        final resTuple = await runHegelTest(
          (tc) {
            try {
              tc.draw(endlessTuple);
              fail('expected HegelAssumptionViolated');
            } on HegelAssumptionViolated {
              tupleAssumes++;
              rethrow;
            }
          },
          seed: 42,
          testCases: 10,
          database: false,
        );
        expect(tupleAssumes, greaterThan(0));
        expect(resTuple.status, equals(RunStatus.error));

        late final Generator<Object> endlessMap;
        endlessMap = deferred<Object>(
          () => endlessMap.map<Object>((v) => <Object>[v]),
        );
        var mapAssumes = 0;
        final resMap = await runHegelTest(
          (tc) {
            try {
              tc.draw(endlessMap);
              fail('expected HegelAssumptionViolated');
            } on HegelAssumptionViolated {
              mapAssumes++;
              rethrow;
            }
          },
          seed: 42,
          testCases: 10,
          database: false,
        );
        expect(mapAssumes, greaterThan(0));
        expect(resMap.status, equals(RunStatus.error));
      },
    );

    test(
      'bounds fresh-instance deferred chains and fresh-node spanLabel traversal',
      () async {
        Generator<int> freshChain() => deferred<int>(freshChain);
        final chainGen = freshChain();
        expect(chainGen.spanLabel, equals(SpanLabels.deferred));

        final resChain = await runHegelTest(
          (tc) {
            tc.draw(chainGen);
          },
          seed: 42,
          testCases: 1,
          database: false,
        );
        expect(resChain.status, equals(RunStatus.failed));
        expect(
          resChain.failures.first.message,
          contains('Deferred generator chain exceeded'),
        );

        Generator<int> freshMapped() =>
            deferred<int>(() => freshMapped().map((v) => v));
        final mappedGen = freshMapped();
        // spanLabel must terminate cleanly without overflowing the stack.
        expect(() => mappedGen.spanLabel, returnsNormally);

        var mappedAssumes = 0;
        final resMapped = await runHegelTest(
          (tc) {
            try {
              tc.draw(mappedGen);
              fail('expected HegelAssumptionViolated');
            } on HegelAssumptionViolated {
              mappedAssumes++;
              rethrow;
            }
          },
          seed: 42,
          testCases: 10,
          database: false,
        );
        expect(mappedAssumes, greaterThan(0));
        expect(resMapped.status, equals(RunStatus.error));
      },
    );
  });
}
