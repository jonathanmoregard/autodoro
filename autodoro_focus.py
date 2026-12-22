"""Pure policy for the blocker's focus and lock handling, kept out of
autodoro_blocker.py so it can be tested without GTK, X or a screensaver
(scripts/test-focus-policy.sh).
"""

# At most PRESENT_CAP re-presents per PRESENT_WINDOW_SECS, so a focus loss the
# WM keeps re-imposing (another fullscreen client, a missed locker) costs a few
# requests a minute.
PRESENT_CAP = 3
PRESENT_WINDOW_SECS = 60.0


class PresentPolicy:
    """Should the blocker raise itself and take keyboard focus now?

    Asked after a debounce on each focus-lost edge and once after the window
    maps, never on a repeating timer. Never in `--dev` mode. Never while locked:
    the locker must stay on top. Otherwise only while the window is inactive and
    within the rate cap.
    """

    def __init__(self, dev_mode, cap=PRESENT_CAP, window=PRESENT_WINDOW_SECS):
        self.dev_mode = dev_mode
        self.cap = cap
        self.window = window
        self._attempts = []
        self.capped = False  # True while the cap is refusing; for logging edges

    def decide(self, locked, is_active, now):
        """Return True to present now (and record the attempt)."""
        if self.dev_mode or locked or is_active:
            return False
        self._attempts = [t for t in self._attempts if now - t < self.window]
        if len(self._attempts) >= self.cap:
            self.capped = True
            return False
        self.capped = False
        self._attempts.append(now)
        return True


def lock_transition(prev_locked, now_locked):
    """(new_state, exit_now) for one screensaver active-state observation.

    Locking then unlocking dismisses the break. Only the locked -> unlocked edge
    exits: checking just "unlocked now" would dismiss every break the moment it
    opened.
    """
    return now_locked, bool(prev_locked and not now_locked)
