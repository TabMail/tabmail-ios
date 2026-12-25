## ADR-IOS-134: One Phone Sends the Assistant's Google Servers a Limited Number of Calls

**Status:** Active (2026-12-24).

**Context:** Every call the assistant sends to Google's servers for assistants (ADR-IOS-129, ADR-IOS-131) counts against a
daily number that all users of the app share. A phone that keeps asking, by a mistake in the app or an assistant that goes
in circles, must not use up a whole day's number alone, and must end some time.

**Decision:**
1. **4,000 calls in seven days** for each account on a phone, the calendar and mail apart (`GoogleAssistantCalls`). We chose the
   number: far above normal use, so nobody should ever see it, and below what all users share for one day. Days are Google's,
   which end at midnight Pacific time.
2. **Counted where every request passes** (`GoogleAssistantConnection.send`), before it goes out, whatever comes back.
3. **Checked where a call starts** (`GoogleAssistantConnection.start`), and nowhere else. At the limit it throws
   `GoogleAssistantError.usedUp`, and nothing is sent. The change it was for ends as "nothing was changed" and isn't tried again.
   What is under way is finished (`finishing`): the user's answer to a question that is open, with the reads the queue makes for
   it, and finding out how a sent change ended. The queue knows both by `CalendarSend`: a change without one was sent before
   (`calendar(ofChangeTo:neverWaits:send:)`). For these there are 100 calls more (`reserve`). The queue reads such a change at
   every drain until the calendar answers, so without an end of its own this would be the one loop left. When the reserve is
   used up too, the change stays as it is and is read again as soon as old calls drop out, never later than something new may start.
4. **It ends by itself.** The user reads the day on which enough old calls have dropped out.
5. **Kept: one number for each of the last seven days,** in the app's settings (`UserDefaults`), and nothing about the calls. It goes with
   the account. A day after today comes from a clock that was wrong and is dropped, so a clock set back can't lock anybody out.
6. **A tool that can't read the event it was to change says why** (`CalendarToolHelpers.eventNotRead`). "Could not find it" would send the
   assistant looking for it again.

**Consequences:** What the user does without the assistant isn't counted. Two accounts, or the same one on two phones, have a
number each, and it starts again when the app is installed anew. Two calls at the same moment can both be the last one.
