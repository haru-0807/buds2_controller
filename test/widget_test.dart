import 'package:flutter_test/flutter_test.dart';
import 'package:buds2_controller/main.dart';

void main() {
  testWidgets('App launches smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const Buds2ControllerApp());
    expect(find.text('Galaxy Buds2 Controller'), findsOneWidget);
  });
}