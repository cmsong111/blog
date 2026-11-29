---
title: "Redesigning my university Java Swing restaurant app"
description: "Revisit a university Swing app and trace how one window, a card router, and screen-local state change the trip from restaurant search to details and back."
date: 2024-06-15 12:00:00 +0000
tags: [java, swing, refactoring, architecture]
alt_url: /posts/java-swing-refactoring-start/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> I revisited a Swing restaurant app I built for a university Java course. Opening a restaurant used to dispose of the search window. The refactored application keeps the window and lets the search screen keep the state it needs to resume the task.

## The application I built for class

I built the app in the second semester of my second year. The assignment was an object-oriented programming project, and I was learning Spring Boot at the time. I wrote a Swing client and a separate HTTP backend. That gave me a real boundary to work across. A button in a desktop window could send an HTTP request and put the response back on screen. At the time, making that path work was the priority. [Original Swing client](https://github.com/cmsong111/Restaurant-information-system/tree/ff4c621b6e7f216b3ef699975270d896296793fc) · [Original Spring Boot backend](https://github.com/cmsong111/Restaurant-information-system-server/tree/main)

When I first drafted this post in 2024, I looked at the code through a different lens. The coarse packages made responsibilities hard to find. HTTP calls repeated request and response handling. Some views stored data in static fields, fonts were loaded in several places, and diagnostic output went to the console. I recorded two of the smaller changes in my posts on [consolidating logging](/en/posts/java-swing-refactoring-logging/) and [moving HTTP calls to Retrofit](/en/posts/java-swing-refactoring-retrofit2/).

The first plan also considered moving the client to Kotlin. The new Swing screens in the `refactor-v2` snapshot discussed here use Java 17. The app now reads its restaurant catalog from local H2, so basic browsing starts without the original remote backend. For the desktop refactor I used a task that was easy to follow in both versions. Find a restaurant, open its details, and return to the same place in the list. [RSIS revision used in this post](https://github.com/cmsong111/Restaurant-information-system/tree/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6)

![The old RSIS home screen with a search field and cuisine shortcuts](/assets/images/2026-11-30/rsis-legacy-home.png)
_Figure 1. The legacy search home from the project README._

## A list selection used to dispose of the window

The legacy `StoreList` extends `JFrame`. Its constructor turns off layout management and passes absolute positions and sizes to `setBounds()`. A selection listener then gets the selected restaurant, disposes of the list window, and constructs a detail window. The relevant part of the listener fits in a few lines. [Legacy selection listener](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L143-L150)

```java
int index = list.getSelectedIndex();
if (index != -1) {
    StoreHeaderDto store = (StoreHeaderDto) listvalues.getElementAt(index);
    dispose();
    new StoreDetail(store.getId());
}
```

The ID carries everything the detail screen needs to identify the restaurant. Returning to the list takes more information. The search has a query, a region, a selection, and the position of the viewport. Disposing of the list removes the component tree that held some of those values. To restore the exact spot in a rebuilt list, the application would have to pass the state along or save it somewhere separately.

The same design spreads window policy across all screens. Each frame gets its own size, controls, and navigation decisions. Positioning controls with explicit coordinates also means a change in available space gives the layout no way to redistribute it. Those choices kept the first version easy to sketch. They became harder to work with once a list and its details needed to behave as one task.

## One window holds the app and the router swaps the body

The new `MainFrame` has two areas. The sidebar goes on the left and the router owns the center. The router uses a `CardLayout` to display panel content inside the center. It creates a screen on its first visit and keeps the screen instance for later visits. I walk through the reusable window and its screen registry in the [Swing UI template post](/en/posts/java-swing-ui-template/). [Router implementation](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

Keeping a panel in the card container also keeps its list and scroll pane. When the user comes back, the search screen subscribes to its existing state. The list compares the incoming items with the current model before replacing them. If the items match, it leaves the model intact, which lets the viewport stay where the user left it. The router still calls `onLeave()` and `onEnter()`, so the screen can release subscriptions on exit and restore them on return. An interrupted refresh can resume when the screen becomes active again. [Explore screen lifecycle](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L266-L295)

| Task | Legacy path | Refactored path |
| --- | --- | --- |
| Open restaurant details | Dispose of the list frame and construct the detail frame | Keep the main window and switch its body card |
| Return to search | Rebuild a list window and reconstruct its state | Reuse the existing search panel and model |
| Refresh the list | Navigation constructs a window along its execution path | The search controller decides from its criteria and phase |

A shared window fits a search workflow with a single active task. Separate frames still fit independent documents that users need to compare side by side. An owned `JDialog` also fits a short confirmation whose result returns to its parent screen. I choose the window model based on what the user needs to keep visible while working.

![The refactored RSIS explorer with a sidebar, results, and a selected restaurant](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 2. Explore shows the search results and the selected restaurant to the right of the shared sidebar._

![The RSIS detail preview with menus and recent reviews beside the same sidebar](/assets/images/2026-11-30/rsis-detail-menu.png)
_Figure 3. The detail gallery puts Menus and Recent reviews in the shared body. The galleries render the two screens independently._

## Verify a round trip from search to details

The router and search controller can be checked without relying on a manual search. With Java 17 available, run the following commands from the RSIS repository. The first runs the two focused test classes. The second starts the application for the visual check.

```shell
./gradlew test --tests '*CardLayoutRouterTest' --tests '*ExploreControllerTest'
./gradlew run
```

1. Set a region filter and scroll to a restaurant below the first visible rows. Take a note of the selected row and the scroll position.
2. Open the details, then go back. Compare the filter, selection, and scroll position with what you left.
3. Change the search criteria. Check that the list goes back to page one and displays the new rows after the query completes.

The screen check tells me whether the task feels continuous. The fake search in the controller test records calls, so it can show whether returning to an already loaded list caused another query. I use the running app to check focus and layout. I use tests to control state transitions and query completion. [Explore controller tests](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L114)

## What I check when adding a screen

- Register the panel in the shared body and verify where its navigation leads.
- Give search criteria, selection, and results a clear owner.
- Release subscriptions and pending work when the screen leaves. Restart only the work that needs to resume.
- Repeat the trip to details and back with the same search criteria before adding a new interaction.
