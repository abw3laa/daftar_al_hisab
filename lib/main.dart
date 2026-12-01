import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'l10n/app_localizations.dart';
import 'providers/app_data.dart';
import 'screens/home_shell.dart';
import 'theme/app_theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DaftarAlHisabApp());
}

class DaftarAlHisabApp extends StatefulWidget {
  const DaftarAlHisabApp({super.key});

  @override
  State<DaftarAlHisabApp> createState() => _DaftarAlHisabAppState();
}

class _DaftarAlHisabAppState extends State<DaftarAlHisabApp> {
  late final AppData _appData;

  @override
  void initState() {
    super.initState();
    _appData = AppData();
    _initialize();
  }

  String? _startupError;

  Future<void> _initialize() async {
    try {
      await _appData.init();
      if (mounted) setState(() => _startupError = null);
    } catch (e) {
      if (mounted) setState(() => _startupError = e.toString());
    }
  }

  @override
  void dispose() {
    _appData.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider<AppData>.value(
      value: _appData,
      child: Consumer<AppData>(
        builder: (context, appData, _) {
          return MaterialApp(
            title: AppLocalizations.t('app_name', appData.language),
            debugShowCheckedModeBanner: false,
            locale: Locale(appData.language.code),
            supportedLocales: const [Locale('ar'), Locale('en'), Locale('tr')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.light(),
            darkTheme: AppTheme.dark(),
            themeMode: appData.darkMode ? ThemeMode.dark : ThemeMode.light,
            builder: (context, child) {
              return Directionality(
                textDirection: appData.language.textDirection,
                child: child ?? const SizedBox.shrink(),
              );
            },
            home: _startupError != null
                ? Scaffold(
                    body: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.error_outline, size: 48),
                          const SizedBox(height: 16),
                          Text(_startupError!, textAlign: TextAlign.center),
                          const SizedBox(height: 16),
                          FilledButton(
                            onPressed: () {
                              setState(() => _startupError = null);
                              _initialize();
                            },
                            child: Text(appData.language.code == 'ar' ? 'إعادة المحاولة' : appData.language.code == 'tr' ? 'Tekrar dene' : 'Retry'),
                          ),
                        ]),
                      ),
                    ),
                  )
                : appData.isLoading ? const _SplashScreen() : const HomeShell(),
          );
        },
      ),
    );
  }
}

class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF091426),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: Image.asset(
                'assets/icon/app_icon.png',
                width: 96,
                height: 96,
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              'دفتر الحساب',
              style: TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 24),
            const CircularProgressIndicator(color: Colors.white),
          ],
        ),
      ),
    );
  }
}
