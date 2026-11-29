---
title: "Add keyboard navigation to custom Swing components"
description: "Bind keyboard actions to custom Swing filters, lists, and tabs. Follow focus through a restaurant search without reaching for the mouse."
date: 2026-11-30 00:00:06 +0900
tags: [java, swing, testing]
alt_url: /posts/java-swing-keyboard-navigation/
---

> I use Swing key bindings to open a filter, navigate search results, and switch detail tabs in my restaurant app. Each custom component keeps its own keys and shows where keyboard input will go next.

The examples use Java 17 and come from the Restaurant Information System (RSIS).

## Start with a job you can finish without a mouse

I wanted to search for a restaurant, choose a district, open a result, and reach a different tab in the detail view. The key design follows that path. Tab and Shift+Tab move between controls. An arrow key or Enter does something within the control that currently owns focus.

| Focused control | Keys | Result |
| --- | --- | --- |
| District filter chip | Enter or Down | Open the menu |
| Results list | Up, Down, or Enter | Select a row or open its detail view |
| Detail tab bar | Left, Right, Home, or End | Select the neighboring, first, or last tab |

The filter opens a Swing popup menu and seeds its selection path with the active option. That makes it possible to start from the current value when opening the filter again. The results list keeps the navigation provided by `JList` and defines Enter for opening one restaurant. RSIS draws its detail tabs as a single widget, so the tab bar binds the arrows to its own selection index. [RSIS filter chip](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/FilterChip.java#L44-L67) · [Popup selection path](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/DropdownMenu.java#L67-L94)

## Bind a key to an action at the right scope

An `InputMap` turns a keystroke into an action name. The component's `ActionMap` looks up the name and dispatches the action. This gives Enter and Down on the district chip one shared operation named `open`. It also lets a test invoke the action on the EDT without synthesizing a desktop key press.

Use `WHEN_FOCUSED` for a key that belongs to one widget. That lets a focused text field keep its caret movement, and another button keep its Enter behavior. Swing also checks bindings on ancestor containers and in the focused window when appropriate. I reserve ancestor scope for actions that belong to a group of controls. Window scope fits a window-level shortcut with a distinct key combination. It is easy to get collisions by registering the same window-level shortcut on several widgets. When a built-in Swing control already provides the behavior, keep its bindings and add only the action your application needs. [Oracle's Swing key binding tutorial](https://docs.oracle.com/javase/tutorial/uiswing/misc/keybinding.html)

This Java 17 example adds an Enter action to a list while leaving its arrow navigation alone. Save it as `ListKeys.java` and run `java ListKeys.java` in a desktop session. Move focus from the text field to the list, choose a row, and press Enter. The status label changes when a row is selected.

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

RSIS follows the same state check in its results list. The open action reads the selection and calls the same application callback used by a double-click. An empty selection leaves the current screen alone. [RSIS list key binding and callback](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/widget/RestaurantList.java#L101-L123)

## Draw selection and focus as separate states

The selected tab tells me which panel I'm viewing. The focus indicator tells me where the next keyboard command will land. I can leave the Reviews tab selected and Tab to a button elsewhere. At that point I expect the selected styling to stay visible and the tab's focus ring to disappear.

The RSIS tab bar repaints when focus enters or leaves. Its paint code checks the focus owner when deciding whether to draw the ring. Focus can come from a mouse click as well as from Tab. A ring that follows the real focus owner makes it easier to resume keyboard use after a click. [RSIS tab bar focus handling](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L46-L98)

I also expose the current label and position through the accessible context. The tab bar reports a page-tab-list role and names the selected tab. A filter chip includes the filter name and current value. This metadata can be checked in code. Screen reader output depends on the way the desktop and assistive technology present the component, so I check that in a running session when needed. [RSIS accessible tab name and role](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/main/java/org/example/rsis/ui/components/base/TabBar.java#L164-L180)

![The district filter menu with its first choice focused after an Enter key press](/assets/images/2026-11-30/rsis-keyboard-filter.png)
_Figure 1. Pressing Enter opens the district choices in the running Swing window._

![A focus ring on the RSIS Reviews tab after pressing the right arrow](/assets/images/2026-11-30/rsis-keyboard-review-tab.png)
_Figure 2. After Enter opens the details, the right arrow selects Reviews with the tab bar focused._

## Check the action in a test and the focus path on a desktop

In a headless test I can select a known restaurant, invoke the `open` action, and check the callback. The existing RSIS test uses this approach. It covers the decision about which restaurant to open. A desktop run covers the rest of the path, including popup navigation and how the visible focus moves between components. [RSIS component test](https://github.com/cmsong111/Restaurant-information-system/blob/9a2b2b9bb6a7922c5aea9ef37d156b0a05b820d6/src/test/java/org/example/rsis/ui/components/ComponentsTest.java#L109-L124)

```bash
./gradlew test --tests 'org.example.rsis.ui.components.ComponentsTest.restaurantListSelectsByIdAndOpensOnEnter'
```

For the desktop check I start with the search field and put the mouse aside. I Tab to a filter, open it with Enter, move with an arrow, and apply a value. I check Escape independently by reopening the menu and dismissing it. Then I move to the results, open a row, and navigate the detail tabs with the arrow keys. A short recording of that single path makes it clear which control receives each action.

- [ ] Tab and Shift+Tab move through the controls in both directions.
- [ ] The filter opens, accepts a choice, and closes on Escape.
- [ ] The results open the selected restaurant and the detail arrows switch tabs.
- [ ] Focus is visible as it moves, and selected styling remains after focus leaves.
