---
title: "Planning a refactor of a Java Swing restaurant app"
description: "Review a Java Swing class project and plan improvements to its package layout, HTTP client, view state, resource loading, and logging."
date: 2024-06-15 12:00:00 +0000
tags: [java, swing, refactoring]
alt_url: /posts/java-swing-refactoring-start/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> I reopened a Swing restaurant lookup app I built for a university Java course. Looking at it after the course helped me identify what made the working application harder to change.

## Why I built a separate server

I wrote the desktop client in the second semester of my second year. I was learning Spring Boot at the time, so I built a separate backend and connected the Swing app to it over HTTP. That was more work than the assignment required, but it gave me a first chance to divide behavior between a client and a server.

- [Swing client source](https://github.com/cmsong111/Restaurant-information-system/tree/main)
- [Spring Boot backend source](https://github.com/cmsong111/Restaurant-information-system-server/tree/main)

At the time, I cared most about making the search work. Revisiting the project gave me a concrete refactoring exercise. I could trace one user action, identify what made it fragile, and improve a boundary without replacing the whole application.

## What makes the client hard to change

| Problem | Where it shows up |
| :--- | :--- |
| Coarse packages | The uppercase `DTO`, `PAGE`, and `HTTP` buckets give little guidance as new responsibilities accumulate. |
| Repeated HTTP code | Each API method builds a request, handles failures, and converts the JSON through Gson. |
| Global view state | `HomePage` and `DetailPage` store fetched data in `static` fields that any other view can change. |
| Resource loading in views | Font and other resource loading code is repeated across the UI. |
| Console prints | `System.out.println()` gives the application no log levels or built-in file rotation. |

The first three issues amplify one another. Adding a search changes both HTTP code and mutable state on a screen. That makes it difficult to exercise the data flow without creating parts of the UI. Resource loading and logging are smaller seams that can be cleaned up independently.

## The refactoring sequence

1. Separate the client into lowercase packages based on responsibility. Keep views, application state, and HTTP adapters discoverable.
2. Move screen data into a model or controller instead of keeping it in shared static fields. Give each view a clear input and a clear way to hand off user actions.
3. Introduce Kotlin where it simplifies the client code and removes the need for Lombok-generated boilerplate.
4. Describe the HTTP API through Retrofit interfaces and share the transport configuration.
5. Move network calls off Swing's event dispatch thread. Evaluate a coroutine or another asynchronous approach with a clear path back to the UI thread.

I started with [SLF4J and Logback](/en/posts/java-swing-refactoring-logging/) because the change is small and makes later work easier to inspect. I also documented the [move to Retrofit](/en/posts/java-swing-refactoring-retrofit2/) with a client example.

## How I plan to check the changes

I want a new endpoint to require an interface declaration and a DTO without repeating response cleanup in a view. I also want a search to leave the UI responsive, with ownership of the result visible in one place. To check the refactor, I can run the same search as before, inspect which object owns its state, and confirm that diagnostic output follows the configured log levels.
