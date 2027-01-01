import pytest
import time
from unittest.mock import patch


class TestCircuitBreaker:
    def test_starts_closed(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=3600)
        assert cb.is_open is False
        assert cb.consecutive_failures == 0

    def test_opens_after_threshold(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=3600)
        for _ in range(5):
            cb.record_failure()
        assert cb.is_open is True

    def test_stays_closed_below_threshold(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=3600)
        for _ in range(4):
            cb.record_failure()
        assert cb.is_open is False

    def test_resets_on_success(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=3600)
        for _ in range(4):
            cb.record_failure()
        cb.record_success()
        assert cb.consecutive_failures == 0
        assert cb.is_open is False

    def test_blocked_opens_with_longer_pause(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=10, block_pause_seconds=60)
        cb.record_blocked()
        assert cb.is_open is True
        assert cb.seconds_until_close > 10

    def test_closes_after_pause_expires(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=0.0, block_pause_seconds=0.0)
        for _ in range(5):
            cb.record_failure()
        assert cb.is_open is True
        time.sleep(0.01)
        assert cb.is_open is False

    def test_seconds_until_close_zero_when_closed(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=3600)
        assert cb.seconds_until_close == 0.0

    def test_permanent_open_never_expires_or_resets_on_success(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker()

        cb.open_permanently("billing_exhausted")
        cb.record_success()

        assert cb.is_open is True
        assert cb.is_permanently_open is True
        assert cb.open_reason == "billing_exhausted"
        assert cb.seconds_until_close == float("inf")

    def test_permanent_open_requires_explicit_resume(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker()
        cb.open_permanently("control_unavailable")

        cb.resume_permanent()

        assert cb.is_open is False
        assert cb.is_permanently_open is False
        assert cb.open_reason is None

    def test_resuming_permanent_state_preserves_temporary_breaker(self):
        from worker.backoff import CircuitBreaker
        cb = CircuitBreaker(block_pause_seconds=60)
        cb.record_blocked()
        cb.open_permanently("proxy_control:paused")

        cb.resume_permanent()

        assert cb.is_permanently_open is False
        assert cb.is_open is True
        assert cb.seconds_until_close > 0


class TestMintPause:
    def _breaker(self, monkeypatch):
        from worker import backoff as module
        clock = {"now": 1000.0}
        monkeypatch.setattr(module.time, "monotonic", lambda: clock["now"])
        cb = module.CircuitBreaker(failure_threshold=5, pause_seconds=600, block_pause_seconds=30)
        return cb, clock

    def test_pause_starts_at_third_failure_and_grows_up_to_one_hour(self, monkeypatch):
        cb, clock = self._breaker(monkeypatch)
        cb.record_mint_failure()
        cb.record_mint_failure()
        assert cb.is_open is False
        for expected in (300, 900, 1800, 3600, 3600):
            cb.record_mint_failure()
            assert cb.is_open is True
            assert cb.seconds_until_close == expected
            clock["now"] += expected
            assert cb.is_open is False

    def test_failures_already_in_flight_do_not_lengthen_the_pause(self, monkeypatch):
        cb, _clock = self._breaker(monkeypatch)
        for _ in range(5):
            cb.record_mint_failure()
        assert cb.seconds_until_close == 300

    def test_case_outcomes_do_not_clear_or_shorten_the_pause(self, monkeypatch):
        cb, _clock = self._breaker(monkeypatch)
        for _ in range(3):
            cb.record_mint_failure()
        cb.record_blocked()
        assert cb.seconds_until_close == 300
        cb.record_success()
        assert cb.seconds_until_close == 300

    def test_mint_success_resets_streak_and_pause(self, monkeypatch):
        cb, clock = self._breaker(monkeypatch)
        for _ in range(3):
            cb.record_mint_failure()
        clock["now"] += 300
        cb.record_mint_failure()
        cb.record_mint_success()
        assert cb.is_open is False
        cb.record_mint_failure()
        cb.record_mint_failure()
        assert cb.is_open is False

    def test_alert_is_taken_once_per_streak(self, monkeypatch):
        cb, clock = self._breaker(monkeypatch)
        assert cb.take_mint_pause_alert() is False
        for _ in range(3):
            cb.record_mint_failure()
        assert cb.take_mint_pause_alert() is True
        assert cb.take_mint_pause_alert() is False
        clock["now"] += 300
        cb.record_mint_failure()
        assert cb.take_mint_pause_alert() is False
        cb.record_mint_success()
        for _ in range(3):
            cb.record_mint_failure()
        assert cb.take_mint_pause_alert() is True
