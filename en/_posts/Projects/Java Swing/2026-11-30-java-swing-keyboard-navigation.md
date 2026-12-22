---
title: "Add keyboard navigation to custom Swing components"
description: "Use Swing key bindings to open a filter, select a restaurant, and switch tabs. Draw a focus ring so users can see which control will receive the next key."
date: 2026-11-30 00:00:06 +0900
tags: [java, swing, testing]
alt_url: /posts/java-swing-keyboard-navigation/
---

> In my restaurant app, I wanted to get from the search field to a detail tab using the keyboard. I bound the keys to the controls that use them and added a focus ring so you can see where the next key will go.

The examples use Java 17 and come from the Restaurant Information System (RSIS).

## Start with a job you can finish without a mouse

Start in the search field, choose a district, open a result, then move to a different tab in the detail view. Tab and Shift+Tab move between controls. The arrows and Enter act on whichever control has focus.

| Focused control | Keys | Result |
| --- | --- | --- |
| District filter chip | Enter or Down | Open the menu |
| Results list | Up, Down, or Enter | Select a row or open its detail view |
| Detail tab bar | Left, Right, Home, or End | Select the neighboring, first, or last tab |

When I open the district filter, the popup menu highlights the current option. The arrows start moving from that option. The results list uses the arrow bindings from `JList` and adds Enter to open the selected restaurant. I draw the detail tabs as a single control, so the tab bar handles arrow presses by changing the selected index. [RSIS filter chip](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/FilterChip.java#L44-L67) · [Popup selection path](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/DropdownMenu.java#L67-L94)

## Bind a key to an action at the right scope

Swing separates key recognition from execution using two maps: `InputMap` maps a `KeyStroke` to an action key, and `ActionMap` maps that key to an `Action` instance. On the district filter chip, both `Enter` and `Down` map to the same `open` action. Because the behavior lives in `ActionMap`, a headless unit test can look up `open` and run it directly on the Event Dispatch Thread (EDT) without synthesizing OS-level key events.

Choosing `InputMap` and `ActionMap` over a raw `KeyListener` is a deliberate trade-off. A `KeyListener` only receives events while its exact component holds focus, easily drops keys when focus moves to a child component, and can't be exercised cleanly without a live window. Key bindings also give you three explicit scopes: `WHEN_FOCUSED` for widget-local keys, `WHEN_ANCESTOR_OF_FOCUSED_COMPONENT` for actions shared by a parent container, and `WHEN_IN_FOCUSED_WINDOW` for window-wide shortcuts.

I keep `WHEN_FOCUSED` for every widget-local action. That way, the filter chip's bindings stay out of the way when the arrow keys move the text caret inside the search field or when `Enter` activates a button elsewhere. Whenever Swing's built-in `JList` or `JTabbedPane` already ships standard navigation bindings, I preserve them and layer only the missing application action on top. [Oracle's Swing key binding tutorial](https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html)

> Avoid registering `Enter` or arrow keys in `WHEN_IN_FOCUSED_WINDOW`. Window-wide bindings intercept those keys even when the user is moving the cursor inside a `JTextField` or scrolling a `JList`, causing unexpected navigation jumps. Reserve window scope for modifier shortcuts (such as `Ctrl+F` or `Escape`) and keep navigation keys strictly in `WHEN_FOCUSED`.
{: .prompt-warning }

Save the Java 17 example as `ListKeys.java` and run `java ListKeys.java` in a desktop session. Tab from the text field to the list, use the arrows to choose a row, and press Enter. The status label shows which restaurant you opened.

```java
import java.awt.BorderLayout;
import java.awt.event.ActionEvent;
import java.awt.event.KeyEvent;
import javax.swing.*;

class ListKeys {
    public static void main(String[] args) {
        SwingUtilities.invokeLater(() -> {
            var list = new JList<>(new String[]{"Spring Cafe", "Riverside Grill"});
            var status = new JLabel("Choose a restaurant to open");
            list.getAccessibleContext().setAccessibleName("Restaurant search results");
            list.getInputMap(JComponent.WHEN_FOCUSED)
                    .put(KeyStroke.getKeyStroke(KeyEvent.VK_ENTER, 0), "open");
            list.getActionMap().put("open", new AbstractAction() {
                @Override
                public void actionPerformed(ActionEvent event) {
                    String selected = list.getSelectedValue();
                    if (selected != null) {
                        status.setText("Opened " + selected);
                    }
                }
            });

            var frame = new JFrame("Keyboard restaurant search");
            frame.setDefaultCloseOperation(WindowConstants.EXIT_ON_CLOSE);
            var search = new JTextField();
            search.getAccessibleContext().setAccessibleName("Search by restaurant name");
            frame.add(search, BorderLayout.NORTH);
            frame.add(new JScrollPane(list), BorderLayout.CENTER);
            frame.add(status, BorderLayout.SOUTH);
            frame.setSize(360, 220);
            frame.setVisible(true);
        });
    }
}
```

In RSIS, `Enter` and a mouse double-click both delegate to the same `openSelectedRestaurant()` method so keyboard and pointer behavior never diverge. Pressing `Enter` when no row is selected is a safe no-op that leaves the screen unchanged rather than throwing an index error or opening a blank detail view. Keeping that single entry point also means adding analytics, logging, or loading guards happens in one place instead of duplicating logic across mouse and keyboard listeners. [RSIS list key binding and callback](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L101-L123)

## Draw selection and focus as separate states

With Reviews selected, press Tab to move to another button. The app still shows the reviews, and the Reviews tab stays selected. Its focus ring disappears because the next keystroke goes to the button.

The tab bar repaints whenever it gains or loses focus, and its `paintComponent` method checks `isFocusOwner()` before drawing the ring. Even if you click a tab with the mouse and later switch back to the keyboard, the ring still shows accurately whether the tab bar currently owns keyboard input. [RSIS tab bar focus handling](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L46-L98)

Building a custom `TabBar` instead of styling a stock `JTabbedPane` comes with a clear trade-off: painting the bar myself lets me match Figma design tokens and draw a clean focus ring, but I also take responsibility for implementing `Left`, `Right`, `Home`, and `End` bindings plus accessibility metadata. Without those extras, keyboard and assistive-technology users lose functionality that `JTabbedPane` provides by default.

To keep assistive tools informed, `TabBar` exposes the `PAGE_TAB_LIST` accessible role and updates its accessible name with the selected tab's label and position. Similarly, each `FilterChip` includes both the filter title and its currently active value in its accessible name. Automated tests can verify those properties directly, while a real desktop run with a screen reader confirms how they are spoken aloud. [RSIS accessible tab name and role](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L164-L180)

![The district filter menu with its first choice focused after an Enter key press](/assets/images/2026-11-30/rsis-keyboard-filter.png)
_Figure 1. Pressing Enter opens the district choices in the running Swing window._

![A focus ring on the RSIS Reviews tab after pressing the right arrow](/assets/images/2026-11-30/rsis-keyboard-review-tab.png)
_Figure 2. After Enter opens the details, the right arrow selects Reviews with the tab bar focused._

## Check the action in a test and the focus path on a desktop

Testing keyboard workflows splits cleanly into two layers: fast headless checks for action logic and brief live desktop runs for focus traversal. In a headless unit test, I can populate the list, select a known restaurant by ID, invoke the `open` action from `ActionMap`, and assert that the callback received the expected entry. The existing RSIS component test uses this pattern, so it runs reliably in CI without a window manager. What a headless test can't prove is how the OS focus subsystem behaves around heavyweight popups, whether `Escape` returns focus to the triggering filter chip, or whether the visible focus ring stays crisp on both light and dark backgrounds. A short desktop pass fills that gap. [RSIS component test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L109-L124)

```bash
./gradlew test --tests 'org.example.rsis.ui.components.ComponentsTest.restaurantListSelectsByIdAndOpensOnEnter'
```

For the desktop check, start at the search field and use `Tab` to reach a filter chip. Open it with `Enter`, move with the arrows, and select a value. Reopen the menu and dismiss it with `Escape`, confirming focus doesn't get lost when the popup closes. Then `Tab` to the results list, pick a restaurant with `Enter`, and move to the detail tab bar to switch tabs with the arrows.

## Keyboard navigation checklist

Before shipping a custom Swing control with keyboard bindings, verify both headless action logic and live focus traversal:

- [ ] `Tab` and `Shift+Tab` move through the search field, filters, results list, and detail tabs in both directions without traps.
- [ ] The filter chip opens on `Enter` or `Down`, accepts an arrow-key choice, and closes cleanly on `Escape`.
- [ ] The results list opens the selected restaurant on `Enter`, and the detail tab bar switches tabs on `Left`, `Right`, `Home`, and `End`.
- [ ] Focus rings follow keyboard focus clearly, while selected styling stays intact after focus moves away.

{% linkpreview "https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html" %}
{% linkpreview "https://docs.oracle.com/en/java/javase/17/docs/api/java.desktop/javax/accessibility/AccessibleContext.html" %}
