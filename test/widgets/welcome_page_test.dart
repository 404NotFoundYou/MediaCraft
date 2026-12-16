import 'package:aves/app_flavor.dart';
import 'package:aves/l10n/l10n.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/theme/durations.dart';
import 'package:aves/widgets/welcome_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(setUpAllServices);
  setUp(setUpServices);
  tearDownAll(tearDownAllServices);

  testWidgets('首次启动旋转屏幕时保留用户选择，条款滚动条只连接正文', (tester) async {
    await tester.binding.setSurfaceSize(const Size(460, 950));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<Settings>.value(value: settings),
          Provider<AppFlavor>.value(value: AppFlavor.play),
          Provider<DurationsData>.value(value: DurationsData()),
        ],
        child: const MaterialApp(
          localizationsDelegates: [_AsyncLocalizations(), ...AppLocalizations.localizationsDelegates, ...GlobalMaterialLocalizations.delegates],
          supportedLocales: AppLocalizations.supportedLocales,
          home: WelcomePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(settings.isErrorReportingAllowed, isFalse);
    await tester.tap(find.byKey(const Key('apps-checkbox')));
    await tester.pumpAndSettle();
    expect(settings.isInstalledAppAccessAllowed, isTrue);
    for (final size in [const Size(950, 460), const Size(460, 950)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(settings.isInstalledAppAccessAllowed, isTrue);
      expect(settings.isErrorReportingAllowed, isFalse);
      final controller = tester.widget<Scrollbar>(find.byType(Scrollbar)).controller!;
      expect(controller.positions, hasLength(1));
      expect(controller.position.maxScrollExtent, greaterThan(0));
    }
  });
}

// The compatibility bridge reloads localizations. The text and its scrollbar must appear together.
class _AsyncLocalizations extends LocalizationsDelegate<String> {
  const new();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<String> load(Locale locale) async => locale.toString();

  @override
  bool shouldReload(_AsyncLocalizations old) => false;
}
