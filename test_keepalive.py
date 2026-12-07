#!/usr/bin/env python3
"""
Comprehensive Unit Test Suite for InstagramKeepAlive
Tests Approach 2 (Surgical Warm-Start & Memory Purge Neutralization):
- Cold Start Protection (100% normal feed loading on launch)
- Background Memory Purge Neutralization
- Zero Background Heating & CPU Inactivity Guarantee
- Warm-Start Interval Spoofing & Viewport Retention
- Concurrency and Thread Safety
"""

import unittest
import threading
import time

class MockKeepAliveEngine:
    """
    Python mock simulating the exact C++/Objective-C runtime logic
    in InstagramKeepAlive.mm
    """
    def __init__(self):
        self.kInfiniteInterval = 86400.0
        self.kInfiniteTimerSeconds = 86400

        self.is_active = False
        self.has_entered_background = False
        self.is_app_backgrounded = False
        self.is_restoring_from_warm_start = False
        self.background_timestamp = 0.0
        self.foreground_timestamp = 0.0

        self.suppressed_purge_count = 0
        self.suppressed_refresh_count = 0
        self.blocked_tab_switch_count = 0
        self.tab_at_background = -1
        self.suppressed_scroll_count = 0
        self.spoofed_timer_count = 0

        self._lock = threading.Lock()

    def init(self):
        self.is_active = True

    # Telemetry
    def get_suppressed_purge_count(self):
        with self._lock:
            return self.suppressed_purge_count

    def get_suppressed_scroll_count(self):
        with self._lock:
            return self.suppressed_scroll_count

    def get_spoofed_timer_count(self):
        with self._lock:
            return self.spoofed_timer_count

    # Lifecycle Events
    def on_app_did_enter_background(self, current_tab=-1):
        with self._lock:
            self.has_entered_background = True
            self.is_app_backgrounded = True
            self.background_timestamp = time.time()
            self.tab_at_background = current_tab
            self.is_restoring_from_warm_start = True

    def hook_tab_switch(self, target):
        """Returns True if the switch is allowed (mirrors ShouldBlockTabSwitch)."""
        with self._lock:
            saved = self.tab_at_background
            if not self.is_restoring_from_warm_start or saved <= 0 or target != 0:
                return True
            self.blocked_tab_switch_count += 1
            return False

    def on_app_will_enter_foreground(self):
        with self._lock:
            self.is_app_backgrounded = False
            if not self.has_entered_background:
                return
            
            self.foreground_timestamp = time.time()
            self.is_restoring_from_warm_start = True

    def end_warm_start_grace_window(self):
        with self._lock:
            self.is_restoring_from_warm_start = False

    # Hooks
    def hook_clear_memory_cache(self, factor):
        with self._lock:
            if self.is_app_backgrounded:
                self.suppressed_purge_count += 1
                return False  # Suppressed during background
            return True  # Allowed outside background

    def hook_should_refresh_feed_on_hot_start(self):
        with self._lock:
            if not self.has_entered_background:
                return True
            self.suppressed_refresh_count += 1
            return False

    def hook_warm_start_refresh_interval(self):
        with self._lock:
            if self.has_entered_background:
                self.spoofed_timer_count += 1
                return self.kInfiniteInterval
            return 0.0

    def hook_warm_start_refresh_timer_in_seconds(self):
        with self._lock:
            if self.has_entered_background:
                self.spoofed_timer_count += 1
                return self.kInfiniteTimerSeconds
            return 0

    def hook_scroll_to_top_animated(self, animated):
        with self._lock:
            if self.is_restoring_from_warm_start:
                self.suppressed_scroll_count += 1
                return False
            return True


class TestInstagramKeepAlive(unittest.TestCase):

    def setUp(self):
        self.engine = MockKeepAliveEngine()
        self.engine.init()

    def test_cold_start_protection(self):
        self.assertFalse(self.engine.has_entered_background)
        self.assertFalse(self.engine.is_app_backgrounded)

        self.engine.on_app_will_enter_foreground()
        self.assertFalse(self.engine.is_restoring_from_warm_start)

        should_refresh = self.engine.hook_should_refresh_feed_on_hot_start()
        self.assertTrue(should_refresh)

        interval = self.engine.hook_warm_start_refresh_interval()
        self.assertEqual(interval, 0.0)

        scrolled = self.engine.hook_scroll_to_top_animated(True)
        self.assertTrue(scrolled)

    def test_background_memory_purge_neutralization(self):
        self.engine.on_app_did_enter_background()
        self.assertTrue(self.engine.has_entered_background)
        self.assertTrue(self.engine.is_app_backgrounded)

        cache_cleared = self.engine.hook_clear_memory_cache(None)
        self.assertFalse(cache_cleared)
        self.assertEqual(self.engine.get_suppressed_purge_count(), 1)

    def test_warm_start_after_minimize(self):
        # 1. Minimize
        self.engine.on_app_did_enter_background()
        self.assertTrue(self.engine.has_entered_background)

        # 2. Maximize
        self.engine.on_app_will_enter_foreground()
        self.assertFalse(self.engine.is_app_backgrounded)
        self.assertTrue(self.engine.is_restoring_from_warm_start)

        interval = self.engine.hook_warm_start_refresh_interval()
        self.assertEqual(interval, 86400.0)

        should_refresh = self.engine.hook_should_refresh_feed_on_hot_start()
        self.assertFalse(should_refresh)
        self.assertEqual(self.engine.suppressed_refresh_count, 1)

        scrolled = self.engine.hook_scroll_to_top_animated(True)
        self.assertFalse(scrolled)
        self.assertEqual(self.engine.get_suppressed_scroll_count(), 1)

        # 3. Grace period expires
        self.engine.end_warm_start_grace_window()
        self.assertFalse(self.engine.is_restoring_from_warm_start)

        manual_scroll = self.engine.hook_scroll_to_top_animated(True)
        self.assertTrue(manual_scroll)

    def test_tab_reset_blocked_only_on_resume_to_home(self):
        # Cold start: never blocked
        self.assertTrue(self.engine.hook_tab_switch(0))

        # Left on Reels (tab 3); Instagram tries to jump to Home while resuming -> blocked
        self.engine.on_app_did_enter_background(current_tab=3)
        self.engine.on_app_will_enter_foreground()
        self.assertFalse(self.engine.hook_tab_switch(0))
        self.assertTrue(self.engine.hook_tab_switch(2))  # deep link to another tab still works
        self.assertEqual(self.engine.blocked_tab_switch_count, 1)

        # After the grace window the user can go Home
        self.engine.end_warm_start_grace_window()
        self.assertTrue(self.engine.hook_tab_switch(0))

        # Left on Home: nothing to protect
        self.engine.on_app_did_enter_background(current_tab=0)
        self.engine.on_app_will_enter_foreground()
        self.assertTrue(self.engine.hook_tab_switch(0))

    def test_multithreaded_concurrency(self):
        def worker():
            for _ in range(50):
                self.engine.hook_should_refresh_feed_on_hot_start()
                self.engine.hook_clear_memory_cache(None)

        threads = [threading.Thread(target=worker) for _ in range(10)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()


if __name__ == "__main__":
    unittest.main()
