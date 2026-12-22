---
title: "Build a reusable Java Swing window with CardLayout"
description: "Keep the sidebar while Swing swaps content panels with CardLayout. A screen registry creates each panel the first time you open it."
date: 2026-11-30 00:00:01 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /posts/java-swing-ui-template/
---

> I moved the restaurant list and detail views into one Swing window. The sidebar stays in place, and a screen registry creates each content panel on its first visit.

The example uses Java 17 and requires only the JDK. The RSIS references point to the `refactor-v2` implementation.

## Give the main window one job

My original restaurant list created a `JFrame` and positioned its controls with `setBounds()`. Opening a restaurant constructed a second frame, so both screens managed their own window bounds, title bar, and close behavior independently. Sharing a navigation sidebar across screens would have forced me to duplicate that menu in every frame and keep its active state synchronized across windows. [Original StoreList](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L130-L150)

The new RSIS window owns the chrome shared by Explore, Recommendations, and Settings. Each screen supplies only its content panel and chooses whatever internal layout manager fits its controls. The frame owns the sidebar placement, minimum window size, and close action. Short confirmations or modal prompts belong in an owned `JDialog` that returns focus to the active screen. Separate top-level frames still make sense when users genuinely need two independent documents open side by side.

| User interaction | Swing structure |
| --- | --- |
| Move through sections with a persistent menu | One `JFrame` with a `CardLayout` content area |
| Confirm an action and return to the current screen | An owned `JDialog` |
| Work with two documents in separate windows | Independent `JFrame` instances |

## Keep the sidebar outside CardLayout

I put a `BorderLayout` on the root panel. The sidebar occupies `WEST`, where its preferred width can guide the layout. The router supplies a panel for `CENTER`, which takes the remaining space. Selecting a menu item changes the contents of that center panel. The sidebar remains in the root panel throughout the transition. [MainFrame](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/MainFrame.java#L33-L41)

`BorderLayout` allocates space to the sidebar and the content panel. Inside the content panel, `CardLayout` displays one child at a time. I register each card with a unique string key and pass it to `show(parent, key)`. That call hides the previous card without removing it from the parent. Its text fields and scroll pane can keep their state. [JDK 17 CardLayout documentation](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html)

## Register screens and open them on demand

`RsisApplication` registers a screen factory for each route type. The first visit calls the factory and adds its panel to the card container. Later visits find the same panel by route type. The route instance carries the restaurant ID, so the detail panel can show restaurant 7 and then restaurant 8. Browsing the catalog leaves one detail panel in the card container. [Screen registration](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L267-L285) · [CardLayoutRouter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

The router calls `onLeave()` on the previous screen, invokes `onEnter(route)` on the destination, shows its card, and notifies route listeners. The sidebar uses that notification to highlight the active menu item. Separating navigation from panel lifecycle lets a screen close subscriptions and pause timers as you leave even though its Swing component stays mounted in the card container. I cover the interaction between the router and the list model in [preserving search state](/en/posts/java-swing-restore-list-state/).

This single-window shell comes with clear trade-offs. Caching every visited card in `CardLayout` keeps switches instant, but if an app has dozens of heavy views holding large tables or images, hidden panels will retain memory until you explicitly evict them. Likewise, if users need to compare two records or edit two documents side by side, a single `CardLayout` becomes a bottleneck and separate `JFrame` instances or a split workspace fit better. Because RSIS focuses on one browse-and-inspect workflow at a time, a single `JFrame` paired with lazy screen factories keeps the UI architecture simpler to extend.

> Warning: `CardLayout` computes its preferred size from the largest component added to the container—including hidden cards. With lazy mounting, a card added after the initial `frame.pack()` can require more space than the initial window, so set a deliberate `minimumSize` on the frame and make sure content panels can compact or scroll. Always stop timers and detach listeners in `onLeave()` so hidden cards do not keep consuming CPU or triggering background repaints.
{: .prompt-warning }

## Add a third menu item to a small example

Save this as `SwingShell.java` and run `java SwingShell.java` on a machine with a display. The example opens Explore first. Type something in the field, open Settings, and return. The text is still there because the app displays the same Explore panel again. The registry puts the key, label, and factory in one record. A single entry defines both the sidebar button and the card it opens. Swing creates and displays the window on the event dispatch thread.

```java
import java.awt.BorderLayout;
import java.awt.CardLayout;
import java.awt.Dimension;
import java.awt.GridLayout;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.function.Supplier;
import javax.swing.*;

public class SwingShell {
    record Page(String id, String label, Supplier<JPanel> create) {}

    public static void main(String[] args) {
        SwingUtilities.invokeLater(SwingShell::open);
    }

    private static void open() {
        List<Page> pages = List.of(
                new Page("explore", "Explore", () -> page("Find a restaurant")),
                new Page("settings", "Settings", () -> page("Application settings"))
        );

        CardLayout cards = new CardLayout();
        JPanel content = new JPanel(cards);
        JPanel sidebar = new JPanel(new GridLayout(0, 1, 0, 6));
        JPanel navigation = new JPanel(new BorderLayout());
        navigation.add(sidebar, BorderLayout.NORTH);
        Set<String> mounted = new HashSet<>();

        for (Page page : pages) {
            JButton button = new JButton(page.label());
            button.addActionListener(e -> show(page, content, cards, mounted));
            sidebar.add(button);
        }

        JPanel root = new JPanel(new BorderLayout(12, 0));
        root.setBorder(BorderFactory.createEmptyBorder(12, 12, 12, 12));
        root.add(navigation, BorderLayout.WEST);
        root.add(content, BorderLayout.CENTER);
        show(pages.get(0), content, cards, mounted);

        JFrame frame = new JFrame("Restaurant information");
        frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
        frame.setContentPane(root);
        frame.setMinimumSize(new Dimension(440, 240));
        frame.pack();
        frame.setLocationByPlatform(true);
        frame.setVisible(true);
    }

    private static void show(Page page, JPanel content, CardLayout cards, Set<String> mounted) {
        if (!mounted.contains(page.id())) {
            content.add(page.create().get(), page.id());
            mounted.add(page.id());
        }
        cards.show(content, page.id());
    }

    private static JPanel page(String title) {
        JPanel panel = new JPanel(new BorderLayout(0, 8));
        panel.setPreferredSize(new Dimension(460, 260));
        JPanel form = new JPanel(new BorderLayout(0, 8));
        form.add(new JLabel(title), BorderLayout.NORTH);
        form.add(new JTextField(18), BorderLayout.CENTER);
        panel.add(form, BorderLayout.NORTH);
        return panel;
    }
}
```

Add the following page to the `List.of(...)` call. The loop adds the menu button alongside the others. Give the page a unique ID, then click **About** to create and register its panel.

```java
new Page("about", "About", () -> page("About this application"))
```

For two simple screens, creating both panels at startup is enough. A lazy factory pays off once screens allocate listeners, controllers, or heavier subcomponents that shouldn't run before the user actually opens them, or when you already route by type. If users need multiple independent detail panels open at once, the cache key must include the entity ID rather than just the route class. RSIS displays one restaurant detail at a time, so reusing a single detail view across different IDs avoids unbounded card growth in the container.

![The same RSIS sidebar stays in place as the body switches from Explore to Recommendations to Settings](/assets/images/2026-11-30/rsis-shell-navigation.gif)
_Figure 1. I opened Explore, Recommendations, and Settings in the same window. Watch the panels change to the right of the sidebar._

## Check the center panel at smaller window sizes

On a narrow or short viewport, Explore reduces vertical gaps and card padding. If the content still exceeds the available height, the center panel scrolls. Keeping this responsive layout logic inside `ExploreScreen` rather than `MainFrame` keeps the shared shell decoupled from screen-specific controls: future screens can choose their own compact strategy—tightening spacing, stacking columns, or wrapping in a scroll pane—while the frame simply places the sidebar and hands the active card the remaining area. [Compact Explore layout](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L179-L262)

Run `./gradlew exploreGallery` in RSIS to render `explore-light.png` and `explore-compact-1024.png` under `build/screen-gallery`. Compare the placement of the filters and list in both images. In the running app, open Explore, Recommendations, and Settings from the sidebar while watching the surrounding window. The router test also exercises the lifecycle order and a return from a detail route. [Router test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/navigation/CardLayoutRouterTest.java#L36-L72)

```bash
./gradlew test --tests org.example.rsis.ui.navigation.CardLayoutRouterTest
```

![Wide RSIS Explore view with a sidebar and two content columns](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 2. At the wider size, Explore shows the results and preview side by side below the filters._

![RSIS Explore at 1024×680 with filters and search results visible](/assets/images/2026-11-30/rsis-explore-compact.png)
_Figure 3. At 1024×680, Explore uses less padding. This capture has the Haeundae district filter selected._

## Before adding another screen

- [ ] Give each card a unique key, and let the shared frame own window sizing and close behavior.
- [ ] Register and display cards on the Swing EDT, keeping database and network work on worker threads.
- [ ] Stop each screen’s timers and close its subscriptions in `onLeave()` when navigating away.
- [ ] Verify keyboard and mouse access to primary inputs and lists at the minimum window size.

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html" %}

{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/BorderLayout.html" %}
