---
title: "Build a reusable Java Swing window with CardLayout"
description: "Build a reusable Swing window with a fixed sidebar, CardLayout navigation, and screen factories. Add a new panel without changing the shared window."
date: 2026-11-30 00:00:01 +0900
tags: [java, swing, architecture, refactoring]
alt_url: /posts/java-swing-ui-template/
---

> I moved RSIS to a single Swing window with a sidebar and a replaceable content area. A small screen registry now decides which panel fills that area and when to create it.

The example uses Java 17 and requires only the JDK. The RSIS references point to the `refactor-v2` implementation.

## Give the main window one job

My original restaurant list created a `JFrame` and positioned its controls with `setBounds()`. Opening a restaurant constructed a second frame. Both screens had to know about window placement and closing behavior. That arrangement made it awkward to build a persistent menu. Every window that needed the menu would have had to mount another copy. [Original StoreList](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/view/store/StoreList.java#L130-L150)

The new RSIS window owns the parts shared by Explore, Recommendations, and Settings. Each feature supplies a body panel. It can use whatever layout fits that screen, while the frame manages the overall layout and the application's close action. A confirmation dialog can still have the main frame as its owner. A tool designed for two independent documents may also benefit from two windows. Those choices follow from how the user works with the screen.

| User interaction | Swing structure |
| --- | --- |
| Move through sections with a persistent menu | One `JFrame` with a `CardLayout` content area |
| Confirm an action and return to the current screen | An owned `JDialog` |
| Work with two documents in separate windows | Independent `JFrame` instances |

## Keep the sidebar outside CardLayout

I put a `BorderLayout` on the root panel. The sidebar occupies `WEST`, where its preferred width can guide the layout. The router supplies a panel for `CENTER`, which takes the remaining space. Selecting a menu item changes the contents of that center panel. The sidebar remains in the root panel throughout the transition. [MainFrame](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/MainFrame.java#L33-L41)

The layout managers solve two different problems. The outer one allocates space to the sidebar and to the body. The inner `CardLayout` selects one child to display in the body. I add each panel with a unique string key, then pass that key to `show(parent, key)`. The method changes visibility within the same parent. The previous card can stay mounted, which matters when it contains a text field or a scrolling list. [JDK 17 CardLayout documentation](https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/java/awt/CardLayout.html)

## Register screens and open them on demand

In RSIS, `RsisApplication` registers the factories for the implemented routes. The router calls a factory on the first visit and registers the resulting panel with `CardLayout`. Later visits reuse it. The route type chooses the card, while the route instance carries the current parameters. A detail route for restaurant 7 and one for restaurant 8 use the same card with different input. That keeps the number of detail panels tied to the screen type as users browse the catalog. [Screen registration](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/RsisApplication.java#L267-L285) · [CardLayoutRouter](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/navigation/CardLayoutRouter.java#L106-L125)

The router calls `onLeave()` on the previous screen, invokes `onEnter(route)` on the destination, shows its card, and tells route listeners about the change. The sidebar can use that notification to update the selected item. A screen can close a subscription on departure even when its panel stays mounted. I cover the interaction between the router and the list model in [preserving search state](/en/posts/java-swing-restore-list-state/).

## Add a third menu item to a small example

Save this as `SwingShell.java` and run `java SwingShell.java` on a machine with a display. The example opens Explore first. Type something in the field, open Settings, and return. Since the same Explore panel is displayed again, the text remains. The registry carries the key, label, and factory in one record so the button and the card can use the same definition. Swing creates and displays the window on the event dispatch thread.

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

Add the following page to the `List.of(...)` call. It gets the same placement and action handling as the other pages. Keep the identifier unique. The first click will create and register the About panel.

```java
new Page("about", "About", () -> page("About this application"))
```

A fixed pair of screens could use two panels constructed at startup. I use a factory when I want lazy initialization or when a registry already owns route registration. If many screen instances need to exist at the same time, a cache keyed only by screen type is too narrow. RSIS displays one restaurant detail at a time, so the same view can receive different IDs.

![The same RSIS sidebar stays in place as the body switches from Explore to Recommendations to Settings](/assets/images/2026-11-30/rsis-shell-navigation.gif)
_Figure 1. Three captures from the running RSIS window show the sidebar staying in place while the center card changes._

## Check the center panel at smaller window sizes

A shared frame makes resizing easier to reproduce. In RSIS the Explore screen reduces vertical gaps and card padding when its viewport gets narrow or short. When the content still needs more height, the body can scroll vertically. Changes to Explore's layout stay in its panel. The shared frame continues to allocate space to the sidebar and to whichever screen is active. [Compact Explore layout](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/screens/explore/ExploreScreen.java#L179-L262)

Run `./gradlew exploreGallery` in RSIS to render `explore-light.png` and `explore-compact-1024.png` under `build/screen-gallery`. Compare the placement of the filters and list in both images. In the running app, open Explore, Recommendations, and Settings from the sidebar while watching the surrounding window. The router test also exercises the lifecycle order and a return from a detail route. [Router test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/navigation/CardLayoutRouterTest.java#L36-L72)

```bash
./gradlew test --tests org.example.rsis.ui.navigation.CardLayoutRouterTest
```

![Wide RSIS Explore view with a sidebar and two content columns](/assets/images/2026-11-30/rsis-explore-light.png)
_Figure 2. The wide gallery view keeps the sidebar beside the filter bar, results, and preview._

![RSIS Explore at 1024×680 with filters and search results visible](/assets/images/2026-11-30/rsis-explore-compact.png)
_Figure 3. The compact gallery reduces spacing. This scenario also applies the Haeundae district filter._

## Before adding another screen

- Give the card a unique key and let the frame manage the window close action.
- Register and display cards on the EDT. Run database and network work on a worker thread.
- Release resources that belong to an active visit when navigating away.
- Check keyboard and mouse access to the main controls at the minimum window size.
