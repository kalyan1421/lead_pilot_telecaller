import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lead_pilot_telecaller/src/routing/app_router.dart';

/// Lead Detail's "View full analysis" button pushed a hand-written
/// `/calls/$callId`, which the router has never declared — go_router matched
/// nothing and showed its "no page found" page. Every call-detail navigation
/// now goes through [callDetailPath]; these tests pin that the path it builds
/// is one the router actually routes.
void main() {
  late ProviderContainer container;
  late GoRouter router;

  setUp(() {
    container = ProviderContainer();
    router = container.read(appRouterProvider);
  });

  tearDown(() => container.dispose());

  bool routes(String location) =>
      !router.configuration.findMatch(Uri.parse(location)).isError;

  test('callDetailPath builds a location the router matches', () {
    final path = callDetailPath('lead-42', 'call-abc');
    expect(path, '/leads/lead-42/calls/call-abc');
    expect(routes(path), isTrue);
  });

  test('the bare /calls/:callId form that caused the bug matches nothing', () {
    expect(routes('/calls/call-abc'), isFalse);
  });

  test('the route pattern and the path builder agree', () {
    expect(callDetailRoute, '/leads/:id/calls/:callId');
    final match = router.configuration.findMatch(
      Uri.parse(callDetailPath('L1', 'C1')),
    );
    expect(match.isError, isFalse);
    expect(match.pathParameters['id'], 'L1');
    expect(match.pathParameters['callId'], 'C1');
  });
}
