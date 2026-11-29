---
title: "Preserve Swing list state when closing a detail view"
description: "Keep search filters, selection, and scroll position when returning from a Swing detail view by reusing the screen and preserving its list model."
date: 2026-11-30 00:00:07 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /posts/java-swing-restore-list-state/
---

> When I return from a restaurant detail view in RSIS, the search panel keeps its filters, selected row, and scroll position. I reuse the panel and leave its list model alone when the results have stayed the same.

> The implementation uses Java 17 and the RSIS `refactor-v2` source.
{: .prompt-info }

## Return to the part of the list you were reading

A restaurant search becomes a comparison as soon as someone opens a second menu. Imagine filtering the list to a district and a food category, scrolling halfway through the results, and opening one restaurant. When you return, you want to continue with the next restaurant from the same part of the list. Seeing the same query in the text field only goes halfway toward that outcome.

I use two separate checks for the return path. The search controller should keep the last completed result without fetching it again. The Swing view should keep the list and viewport that were displaying it. Either can regress independently. For example, a view can receive the previous result from memory and still jump to the top because it rebuilt its list model.

The [shared window and sidebar](/en/posts/java-swing-ui-template/) give the list and detail view a common place to live. The return behavior comes from the way the router and the search panel use that shared window.

## Reuse the card reached by Back

`CardLayout` shows one child of a container at a time. The router adds a card when it creates a screen and indexes screens by route class. Ordinary navigation pushes the current route before opening the next one. Back pops the previous route and shows its existing card. Top-level sidebar navigation clears that stack, which gives the app separate operations for moving across sections and returning from a child view.

This excerpt comes from `CardLayoutRouter.show()`. It calls the current screen's leave hook and passes the incoming route to the next screen before showing its card.

```java
ScreenLifecycle next = screens.computeIfAbsent(route.getClass(), this::create);
if (currentScreen != null) {
    currentScreen.onLeave();
}
next.onEnter(route);
cards.show(container, cardKey(route.getClass()));
```

The route and the panel have different jobs. Two restaurant IDs can use the same detail panel, but that panel still has to read the new ID from the route. The search panel, meanwhile, remains attached to the card container while the details are visible. [Java 17 CardLayout](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html) · [RSIS router](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L48-L125)

## Keep search state and the viewport in their owners

`ExploreState` holds criteria, page, the latest result, and the selected restaurant. The Swing viewport holds its own position. That split keeps Swing geometry out of search logic and lets controller tests exercise search and restoration without laying out a window.

Subscriptions also deliver the current state on entry. The list accordingly receives the old rows as soon as the panel returns. Clearing and repopulating the model at that point would emit removal and insertion events. The list UI and scroll pane would then have to lay out a view that became empty and grew again. The guard in `RestaurantList.setItems()` avoids that work when the rows and their order already match.

```java
public void setItems(List<StoreSummary> items) {
    List<StoreSummary> current = java.util.Collections.list(model.elements());
    if (current.equals(items)) {
        return;
    }
    model.clear();
    model.addAll(items);
    hoverIndex = -1;
    scheduleImageRefresh();
}
```

I restore selection by restaurant ID. A row index can point to another restaurant after sorting or updating a page. The state keeps the selected ID if it still appears in the new results and otherwise falls back to the first row. The list calls `ensureIndexIsVisible()` only when the selected index changes. That condition matters when the user has scrolled away from the selected row before leaving. [RSIS search state](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreState.java#L16-L58) · [RSIS list model and selection](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L125-L212)

## Suspend screen work when the card is hidden

I keep the panel and close its active subscriptions on exit. The leave hook also stops the input timer, detaches image observers, and invalidates the current search request. Entry creates fresh subscriptions. This lets the retained panel display the last result while its access to background work follows its visibility.

There are three return cases. After a completed search, entry uses the existing result. If someone leaves during the first load, the result is missing and entry submits that query again. If they leave during a refresh, the controller keeps the previous page and resumes the interrupted refresh. There is a separate case for text still waiting for the debounce timer. The view remembers the pending timer and restarts it on return. [RSIS screen lifecycle hooks](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L265-L295) · [RSIS controller entry and exit](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreController.java#L55-L72)

## Choose what to retain

| Situation | Approach | Trade-off |
| --- | --- | --- |
| Users regularly move between a manageable list and details | Keep the existing panel and model | Release listeners and image subscriptions on exit |
| Users need the latest results whenever they return | Save the criteria and selection, then refresh | Decide where to land when the selected ID disappears |
| The app rebuilds large panels or restores them after restart | Store criteria, a selected ID, and a scroll anchor | Resolve the anchor after the list is populated and laid out |

I use the first option for in-session navigation. For a panel that must be discarded, save a stable row ID and its offset within the viewport if you need deeper restoration. A raw pixel offset depends on both the results and the row layout. A row anchor gives you a place to resume after changes to fonts, window size, or earlier rows.

![The Jung-gu filter and the selected restaurant near the bottom of the list before opening details](/assets/images/2026-11-30/rsis-list-before-detail.png)
_Figure 1. The list is scrolled down with the Jung-gu district filter applied._

![The same district, restaurant selection, and scroll position after going back](/assets/images/2026-11-30/rsis-list-after-detail.png)
_Figure 2. After going back, the same restaurant is selected and the list viewport still has a vertical offset of 86 pixels._

## Verify both the controller and the view

Run the controller and router tests in the RSIS checkout. The controller tests cover an ordinary return without another query and a return that resumes an interrupted refresh. The router test covers the Back path and lifecycle hooks.

```bash
./gradlew test --tests '*ExploreControllerTest' --tests '*CardLayoutRouterTest'
```

Then pick a filter with enough results to scroll. Before opening a detail card, note the first visible row, selected restaurant, and scroll thumb position. Compare all three immediately after pressing Back. The controller tests cover the query count, and the visual check covers the viewport. Repeat after changing filters to expose any code that resets the model on every activation. [RSIS controller tests](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/screens/explore/ExploreControllerTest.java#L78-L97)

- [ ] Back returns to the existing list panel.
- [ ] An unchanged result preserves the list model.
- [ ] Selection uses a stable ID and scroll restoration is checked separately.
- [ ] Leaving the view releases subscriptions and preserves enough state to resume interrupted work.
