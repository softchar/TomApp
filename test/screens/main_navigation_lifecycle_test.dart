import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/screens/main_navigation.dart';

void main() {
  group('pollingActionFor（生命周期 → 轮询动作）', () {
    test('进后台：暂停轮询', () {
      expect(pollingActionFor(AppLifecycleState.paused), PollingAction.pause);
    });

    test('detached：同样暂停', () {
      expect(pollingActionFor(AppLifecycleState.detached), PollingAction.pause);
    });

    test('回前台：恢复轮询', () {
      expect(pollingActionFor(AppLifecycleState.resumed), PollingAction.resume);
    });

    test('inactive 不动定时器（下拉通知栏/来电横幅会频繁触发）', () {
      expect(pollingActionFor(AppLifecycleState.inactive), PollingAction.none);
    });

    test('hidden 不动定时器', () {
      expect(pollingActionFor(AppLifecycleState.hidden), PollingAction.none);
    });

    test('同一状态重复调用结果稳定（可幂等调用）', () {
      for (var i = 0; i < 3; i++) {
        expect(pollingActionFor(AppLifecycleState.paused), PollingAction.pause);
        expect(pollingActionFor(AppLifecycleState.resumed), PollingAction.resume);
      }
    });
  });
}
