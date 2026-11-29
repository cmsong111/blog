---
title: "Keep the latest result in an asynchronous Swing search"
description: "Debounce Swing search, run queries off the event dispatch thread, and reject late replies that could overwrite a newer result."
date: 2026-11-30 00:00:08 +0900
tags: [java, swing, async, concurrency]
alt_url: /posts/java-swing-latest-async-search/
---

> A Swing search can show the wrong results if an old query finishes after the current one. In RSIS I debounce the input, run the lookup off the event dispatch thread, and check a request token before applying either a result or an error.

> The example uses Java 17 and the local H2 search in RSIS `refactor-v2`.
{: .prompt-info }

## The list has to agree with the search box

Suppose I submit `soup` and follow it with `noodle soup`. The second lookup can finish first. If I display everything in completion order, the first lookup can replace those results a moment later. The text field will still say `noodle soup`, and the list will be showing a different query.

This can happen with a local database as well as an HTTP service. Query cost and executor scheduling vary, and completions are posted back to a separate event queue. I give the search a rule that remains true across those timings. Only the latest submitted request may apply a completion to the screen.

## Wait for a pause in typing

The search screen creates a one-shot Swing `Timer` with a 180 ms delay. Each document change restarts it. A burst of keystrokes fires a single lookup after the typing pauses. The document change handler calls `debounce.restart()` using the timer configured below.

```java
Timer debounce = new Timer(180, event -> controller.changeQuery(search.text()));
debounce.setRepeats(false);
```

Swing runs the timer's action listener on the event dispatch thread (EDT). I use that callback to read the text field and hand the criteria to the controller. The controller updates the request state and submits database work to an executor. After the lookup finishes, a callback goes through `SwingUtilities.invokeLater()` to get back to the EDT.

The delay affects how often searches start. A user can pause for 180 ms, start one search, and then type again while it is still running. The controller needs a rule for two submitted searches regardless of the timer configuration. [Java 17 Swing Timer](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/swing/Timer.html) · [RSIS timer setup](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L185-L194)

## Check the request token where the view changes

Every lookup gets a token from `RequestGate.nextToken()`. The gate attempts to cancel the previous future and increments its counter. Each new task captures the token that belongs to that particular search. Success and failure both check it again on the EDT.

This excerpt shows the acceptance check. The actual controller also looks for a page that has fallen outside the current result range.

```java
if (!gate.isLatest(token)) {
    return;
}
store.update(s -> s.loaded(result));
```

The check belongs inside the callback that applies the result. A worker could check the token, enqueue a callback, and then wait while the EDT starts another search. Comparing the token during the update closes that gap. The same protection applies to errors, so an older query can't cover a newer success with an error panel.

RSIS uses `cancel(false)` for local database work to avoid interrupting an H2 file database read. A running task can still reach its completion code, and an already queued callback may still execute. On screen exit the controller invalidates the token as well. The token determines whether the result can change the view, even when cancellation fails to prevent delivery. [Java 17 Future.cancel](https://docs.oracle.com/en/java/javase/17/docs/api/java.base/java/util/concurrent/Future.html#cancel(boolean)) · [RSIS request gate](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/state/RequestGate.java#L23-L63) · [RSIS search controller](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L124-L165)

The token follows the latest **submitted** request. A previous lookup can still update the list while the latest keystroke waits for the debounce timer. If your screen needs to reject older results as soon as the text changes, invalidate the token in the document listener.

## Keep showing the page you already have

I show a skeleton when the first request has no result to display. Later searches use `REFRESHING` and keep the previous rows visible under a banner. When the current request succeeds, its rows replace the previous page. The banner tells the user why the query and rows may temporarily look different.

The rows still belong to the previous result until replacement. In RSIS, opening one of those rows uses the restaurant ID from that row. For an action that depends on matching the newly typed criteria, consider disabling the action while the results are being refreshed. For the return path from a detail screen, see [how RSIS preserves the search state](/en/posts/java-swing-restore-list-state/).

| Workload | Search strategy | Reason |
| --- | --- | --- |
| Each query reads from a database or network | Debounce, run in a worker, and validate the token | Input frequency and completion order need separate controls |
| Filtering a tiny in-memory list | Apply a quick filter on the EDT | The cost of scheduling work can exceed the lookup |
| Each request records a distinct user action | Track each action separately | Every action needs its own outcome |

I scope the token to one stream of searches. A separate background operation such as saving a form should have its own completion handling. Sharing the search token with that operation could cause routine typing to invalidate a meaningful save response.

![An RSIS refresh banner above the previous results while the new query is pending](/assets/images/2026-11-30/rsis-async-search-refresh.png)
_Figure 1. The controlled search keeps the previous rows and displays the blue refresh banner while the next result is blocked._

![The newer restaurant search results remain visible after the older request completes](/assets/images/2026-11-30/rsis-async-search-latest.png)
_Figure 2. The newer result is released first. The older request completes before this capture, and its rows stay out of the view._

## Make the older request finish last in a test

The RSIS test blocks A on a `CountDownLatch`. It posts B's callback to the EDT, releases A, and waits for A to post its callback. Then it drains the EDT queue before checking that the state still contains B. A really reaches the callback in this test. That distinction matters because canceling a task that hasn't begun can also give you a passing assertion without testing late delivery.

Run the gate and controller tests in the RSIS checkout. The controller suite also checks that a refresh preserves the previous result while the lookup is in flight.

```bash
./gradlew test --tests '*RequestGateTest' --tests '*ExploreControllerTest'
```

For a visual reproduction, use a test search source that lets you release responses individually. Start A, pause long enough for the timer to submit it, and start B. While B is pending, check the refresh banner and the previous rows. Release B and wait for its rows to appear, then release A. The list and its status should continue to describe B after that last callback. [RSIS late-completion test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/state/RequestGateTest.java#L22-L51)

- [ ] The debounce handler hands off slow work without blocking the EDT.
- [ ] The success and error callbacks both apply the token check on the EDT.
- [ ] The first load and a later refresh have distinct presentation states.
- [ ] The race test delivers an older callback after the latest result.
