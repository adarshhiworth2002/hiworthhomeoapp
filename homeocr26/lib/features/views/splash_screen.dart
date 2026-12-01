import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../../viewModels/login_viewmodel.dart';
import '../theme.dart';
import '../widgets/app_responsive.dart';
import 'login_page.dart';
import 'selction_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _contentFade;
  bool _logoPrecached = false;

  @override
  void initState() {
    super.initState();

    // Soft fade for title / loader only — logo stays fully visible so the
    // handoff from the native splash looks like one continuous screen.
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _contentFade = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _controller.forward();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_goNext());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_logoPrecached) return;
    _logoPrecached = true;
    unawaited(
      precacheImage(
        const AssetImage('assets/images/athurasramam_logo.png'),
        context,
      ),
    );
  }

  Future<void> _goNext() async {
    final login = context.read<LoginViewmodel>();
    final minSplash = Future<void>.delayed(const Duration(milliseconds: 900));
    if (!login.isLoggedIn) {
      await login.restoreSession();
    }
    final stayLoggedIn = login.isLoggedIn;
    if (stayLoggedIn) {
      unawaited(login.tryAutoLogin());
    }
    await minSplash;
    if (!mounted) return;

    Navigator.of(context).pushReplacement(
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) =>
            stayLoggedIn ? const SelectionScreen() : const LoginPage(),
        transitionDuration: const Duration(milliseconds: 400),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          return FadeTransition(opacity: animation, child: child);
        },
      ),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final r = AppResponsive.of(context);
    final short = size.height < 560;
    final scale = AppResponsive.scaleClamp(size.shortestSide);
    final logoSize = (short ? 140.0 : 180.0) * scale;
    final titleSize = (short ? 20.0 : 24.0) * scale;
    final subtitleSize = (short ? 14.0 : 16.0) * scale;
    final bottomGap = math.min(40.0, size.height * 0.06);

    return Scaffold(
      body: Container(
        width: double.infinity,
        height: double.infinity,
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [Color(0xFF063A4A), appBlueDeep, appGreenDeep],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Align(
            alignment: Alignment.center,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: r.formMaxWidth),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: r.pagePadding),
                child: Column(
                  children: [
                    const Spacer(flex: 3),
                    // Same size / placement as native launch_background — always opaque.
                    Image.asset(
                      'assets/images/athurasramam_logo.png',
                      width: logoSize,
                      height: logoSize,
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.high,
                      gaplessPlayback: true,
                    ),
                    SizedBox(height: short ? 16 : 28),
                    FadeTransition(
                      opacity: _contentFade,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              'HOMEO ATHURASRAMAM',
                              maxLines: 1,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: titleSize,
                                fontWeight: FontWeight.bold,
                                letterSpacing: short ? 3.2 : 4,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'Natural Healing • Trusted Care',
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: subtitleSize,
                              color: Colors.white.withValues(alpha: 0.7),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(flex: 2),
                    FadeTransition(
                      opacity: _contentFade,
                      child: const SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: appBlue,
                        ),
                      ),
                    ),
                    SizedBox(height: bottomGap),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
