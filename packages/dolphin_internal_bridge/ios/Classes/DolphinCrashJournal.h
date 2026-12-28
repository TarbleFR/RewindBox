#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// Fatal-signal, exit(), and uncaught NSException journal for in-process Dolphin sessions.
///
/// Handlers are installed lazily on the first call to DolphinCrashJournalInstall() (never via a
/// framework constructor), preserving previous signal and exception handlers so unrelated engines
/// and host crash reporting keep their normal behavior. Logging is strictly gated on an active
/// Dolphin session so signals outside Dolphin sessions chain straight through without writing.

/// Opens the journal file and installs handlers once per process. A NULL path or subsequent call
/// is a no-op.
void DolphinCrashJournalInstall(const char *_Nullable path);

/// Enables (non-zero) or disables (0) Dolphin crash logging for the current session.
void DolphinCrashJournalSetSessionActive(int active);

/// Writes one context line (system, gameId, title, dualCore, wiiMenu) to the journal while active.
void DolphinCrashJournalNote(const char *_Nullable text);

#ifdef __cplusplus
}
#endif
