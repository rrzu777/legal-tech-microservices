import time

# Minimum open duration ensures the breaker reads as open immediately after
# being tripped, even when pause_seconds is zero (used in tests).
_MIN_OPEN_SECONDS: float = 1e-4

# Pausa tras minteos fallidos seguidos. Cada uno gasta proxy y golpea al PJUD.
_MINT_FAILURES_BEFORE_PAUSE = 3
_MINT_PAUSES_S = (300.0, 900.0, 1800.0, 3600.0)


class CircuitBreaker:
    def __init__(
        self,
        failure_threshold: int = 5,
        pause_seconds: float = 600.0,
        block_pause_seconds: float = 3600.0,
    ):
        self._failure_threshold = failure_threshold
        self._pause_seconds = pause_seconds
        self._block_pause_seconds = block_pause_seconds
        self.consecutive_failures = 0
        self._open_until: float = 0.0
        self._permanent_reason: str | None = None
        # Aparte de `_open_until`: el resultado de una causa no dice nada sobre
        # el minteo y no puede ni borrar ni acortar esta pausa.
        self._reset_mint_streak()

    def _reset_mint_streak(self) -> None:
        self.consecutive_mint_failures = 0
        self._mint_open_until = 0.0
        self._mint_pauses = 0
        self._mint_alert_taken = False

    def record_mint_failure(self) -> None:
        self.consecutive_mint_failures += 1
        now = time.monotonic()
        if (
            self.consecutive_mint_failures < _MINT_FAILURES_BEFORE_PAUSE
            or now < self._mint_open_until  # ya en vuelo cuando se abrió
        ):
            return
        step = min(self._mint_pauses, len(_MINT_PAUSES_S) - 1)
        self._mint_open_until = now + _MINT_PAUSES_S[step]
        self._mint_pauses += 1

    def record_mint_success(self) -> None:
        self._reset_mint_streak()

    def take_mint_pause_alert(self) -> bool:
        """True una sola vez por racha, para avisar sin repetir."""
        if self._mint_pauses == 0 or self._mint_alert_taken:
            return False
        self._mint_alert_taken = True
        return True

    @property
    def is_open(self) -> bool:
        if self._permanent_reason is not None:
            return True
        if time.monotonic() < self._mint_open_until:
            return True
        if self._open_until == 0.0:
            return False
        if time.monotonic() >= self._open_until:
            self._open_until = 0.0
            self.consecutive_failures = 0
            return False
        return True

    @property
    def seconds_until_close(self) -> float:
        if self._permanent_reason is not None:
            return float("inf")
        now = time.monotonic()
        return max(0.0, self._open_until - now, self._mint_open_until - now)

    def record_failure(self):
        self.consecutive_failures += 1
        if self.consecutive_failures >= self._failure_threshold:
            self._open_until = time.monotonic() + max(self._pause_seconds, _MIN_OPEN_SECONDS)

    def record_blocked(self):
        self.consecutive_failures += 1
        self._open_until = time.monotonic() + max(self._block_pause_seconds, _MIN_OPEN_SECONDS)

    def record_success(self):
        self.consecutive_failures = 0
        if self._permanent_reason is not None:
            return
        self._open_until = 0.0

    @property
    def is_permanently_open(self) -> bool:
        return self._permanent_reason is not None

    @property
    def open_reason(self) -> str | None:
        return self._permanent_reason

    def open_permanently(self, reason: str) -> None:
        self._permanent_reason = reason

    def resume_permanent(self) -> None:
        self._permanent_reason = None
