## ADR-IOS-124: Use Dev Servers Signs In at the Dev Project, and Switching Signs Out First

**Status:** Active (2026-12-14).

**Context:** The dev servers moved to the dev domain (`tabmail.dev`) and their own sign-in project, so a session one
side issues is not accepted by the other. "Use Dev Servers" in the debug menu picks both the servers and the sign-in
project (`BackendConfig.authProject`), and the notification service extension follows the app's mirrored choice.

**Decision:**
1. With Use Dev Servers on, every TabMail server is the dev one and sign-in, refresh, logout and account updates go to
   the dev project with its publishable key. The Apple sandbox purchase receiver alone stays a production deployment.
2. A change of the setting while signed in signs out first, at the project the session came from; when the sign-out
   cannot clear the session, the setting is not changed (`DevServersSwitch`). Locking the debug menu turns the setting
   off, so it goes through the same switch.
3. The setting is stored under a new key, so every install starts on production once: an install that had it on holds
   a production session.
4. Each operation reads the project once, at its start, including sign-out's logout.

**Rationale:** A session's tokens belong to the project that issued them and never go to the other environment's
servers. The same rule holds in the Thunderbird add-on and TabMail Voice.
