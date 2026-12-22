---
title: "Redesigning the Swing restaurant app I built for class"
description: "I moved a university Swing app to one window with CardLayout and kept the search results and scroll position when returning from restaurant details."
date: 2024-06-15 12:00:00 +0000
tags: [java, swing, refactoring, architecture]
alt_url: /posts/java-swing-refactoring-start/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> I built a restaurant search app for a Java course, and opening a restaurant used to close the results window. I moved both screens into one Swing window so going back takes you to the same restaurant and scroll position.

## The application I built for class

I built the app for an object-oriented programming course in my second year of university. I was learning Spring Boot, so I made a separate HTTP backend for the Swing client. For the assignment, I focused on getting the search button to send a request and display the restaurants in the response. [Original Swing client](https://github.com/cmsong111/Restaurant-information-system/tree/ff4c621b6e7f216b3ef699975270d896296793fc) · [Original Spring Boot backend](https://github.com/cmsong111/Restaurant-information-system-server/tree/main)

When I first wrote about the project in 2024, I found the same request and response code in several places. Some views stored their data in static fields, fonts were loaded in multiple classes, and diagnostics went straight to the console. I wrote up two of the fixes separately when I [consolidated logging](/en/posts/java-swing-refactoring-logging/) and [moved HTTP calls to Retrofit](/en/posts/java-swing-refactoring-retrofit2/).

My first plan included a move to Kotlin. I wrote the new screens in `refactor-v2` in Java 17 and moved basic browsing to a local H2 catalog. You can open the restaurant list without starting the course project's server. The interaction I wanted to improve was straightforward. Find a restaurant, open its details, then return to the same spot in the list. [RSIS revision used in this post](https://github.com/cmsong111/Restaurant-information-system/tree/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6)

![The old RSIS home screen with a search field and cuisine shortcuts](/assets/images/2026-11-30/rsis-legacy-home.png)
_Figure 1. The legacy search home from the project README._

## Selecting a restaurant used to close the list window {#a-list-selection-used-to-dispose-of-the-window}

The original `StoreList` extends `JFrame`. Its constructor turns off layout management and positions each panel with `setBounds()`. When you select a restaurant, the listener calls `dispose()` on the list frame and opens a detail window for that restaurant ID. [Original selection listener](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L143-L150)

```java
int index = list.getSelectedIndex();
if (index != -1) {
    StoreHeaderDto store = (StoreHeaderDto) listvalues.getElementAt(index);
    dispose();
    new StoreDetail(store.getId());
}
```

The detail window needs the restaurant ID. Going back to the same spot takes the query, district, selected row, and scroll position. When the list frame goes away, so do the Swing components that held the selection and scroll position. Rebuilding the window means saving those values somewhere and restoring them after the new list has been laid out.

Each screen also sets its own window size and decides where to go when you click a button. The absolute coordinates were quick to lay out for a fixed-size window. A shared sidebar and a resizable main area would have meant repeating that layout and navigation code in every frame.

## The sidebar stays while the main panel changes {#one-window-holds-the-app-and-the-router-swaps-the-body}

In the new `MainFrame`, the sidebar stays on the left. The router uses `CardLayout` to switch the panel in the center. It builds each screen the first time you open it, then reuses the same panel on later visits. The [Swing UI template post](/en/posts/java-swing-ui-template/) shows how I register panels and put the window together. [Router implementation](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

The search panel keeps its list and scroll pane while it's hidden. When you go back, `onEnter()` subscribes to the search state again. The list leaves its model alone if the rows still match, so the viewport stays where you left it. When you open a detail view, `onLeave()` drops the subscriptions and cancels any pending search. If that interrupted a refresh, the screen starts it again on return. [Explore screen lifecycle](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L266-L295)

| Task | Legacy path | Refactored path |
| --- | --- | --- |
| Open restaurant details | Close the list window and create a detail window | Show the detail panel in the same window |
| Return to search | Rebuild the list window and restore its state | Reuse the existing search panel and list model |
| Resize the window | The list window has a fixed size | The layout manager resizes the sidebar and center panel |

In this app, restaurant details are part of the search flow, so keeping both screens in one window fits how people browse. Separate windows still make more sense in a tool where you compare two documents side by side. For a short confirmation such as deleting an entry, a `JDialog` owned by the active window is cleaner than switching the main card.

Reusing cached panels comes with clear trade-offs. You keep the scroll position, selected row, and list model without serializing UI state between frames, and you avoid rebuilding the Swing component tree on every navigation step. The downside is that every visited panel stays in memory, and stale listeners or in-flight background requests can still mutate a hidden panel if you forget to clean them up. That's why the router ties `onEnter()` and `onLeave()` hooks directly to every screen transition: leaving a panel cancels pending searches and drops subscriptions, and returning resumes only the work that was interrupted.

> When you reuse panels inside a `CardLayout`, failing to cancel in-flight queries or detach listeners in `onLeave()` lets late responses overwrite a hidden list model or schedule extra work on the Event Dispatch Thread (EDT) after the user has already moved on. Always pair screen reuse with explicit lifecycle cleanup.
{: .prompt-warning }

Moving basic browsing onto a local H2 catalog involved a similar trade-off. In the original course setup, you had to start the separate Spring Boot server before opening the restaurant list, which slowed down demos and automated checks. Seeding an embedded H2 database makes the desktop client self-contained and repeatable to test, though any future multi-user feature with shared writes would require reconnecting a remote API layer.

Switching from `null` layout and `setBounds()` to layout managers also changed how I think about screen composition. Fixed coordinates let me place widgets quickly for a single window size during the assignment, but they broke as soon as I wanted a persistent sidebar and a resizable results pane. With `MainFrame` owning the outer layout and `CardLayout` swapping the center panel, each screen only manages its own internal spacing rather than recalculating absolute pixel offsets.

![The refactored RSIS explorer with a sidebar, results, and a selected restaurant](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 2. Explore shows the search results and the selected restaurant to the right of the shared sidebar._

![The RSIS detail preview with menus and recent reviews beside the same sidebar](/assets/images/2026-11-30/rsis-detail-menu.png)
_Figure 3. Menus and recent reviews occupy the same area as the search results. Each screenshot came from a separate gallery run._

## Verify a round trip from search to details

From the RSIS repository, run the router and search controller tests with Java 17. Then start the app to check what happens to the selected row and scrollbar when you go back.

```shell
./gradlew test --tests '*CardLayoutRouterTest' --tests '*ExploreControllerTest'
./gradlew run
```

1. Choose a district and scroll past the first few rows. Note the selected restaurant and the position of the scrollbar.
2. Open the details, then go back. Check that the district, selected row, and scrollbar are where you left them.
3. Change the search criteria. Check that the pager returns to page one and the list shows the new results.

The same rows could appear onscreen even if the app queried for them again. The controller test records each call to a fake search service and checks that going back to an already loaded list doesn't add a call. [Explore controller tests](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L114)

## What I check when adding a screen

Before adding a new screen or migrating another multi-frame Swing flow into a single window, I run through four checks:

- [ ] Decide whether the new screen belongs inside the center `CardLayout` panel, needs its own `JFrame`, or fits a modal `JDialog`.
- [ ] Define which screen and controller own the search criteria, selected row, and scroll state across Back navigation.
- [ ] Release subscriptions and cancel pending queries in `onLeave()`, then restart only interrupted work in `onEnter()`.
- [ ] Verify with a controller test that returning to a cached list doesn't trigger redundant queries for data already loaded.

{% linkpreview "https://docs.oracle.com/javase/tutorial/uiswing/layout/card.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html" %}
