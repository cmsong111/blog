---
title: "Streaming release note summaries with Vercel AI SDK"
description: "See how Vercel AI SDK 7 streams a Jekyll release summary into a Next.js page, with screenshots and the actual model and cost from OpenRouter’s log."
date: 2026-12-01 00:00:00 +0900
tags: [ai, llm, typescript, sse]
alt_url: /posts/vercel-ai-sdk-openrouter-streaming/
---

> The browser can display a Jekyll 4.4.0 release summary as text arrives. A Next.js route calls OpenRouter, and Vercel AI SDK 7 streams the response into a React component.

> I ran the example with Node.js 22.23.3, Next.js 16.4.6, `ai` 7.0.185, `@ai-sdk/react` 4.0.190, and `@openrouter/ai-sdk-provider` 3.1.0.
{: .prompt-info }

## Move the release-note summary into the browser

I used the same Jekyll 4.4.0 release-note excerpt as in my [two-model comparison](/en/posts/openrouter-compare-models/). The example loads it into an editable text area. When you submit it, the browser posts the text to `/api/chat`. The Next.js route calls OpenRouter and sends UI message events back to the client. The summary grows as those events arrive.

| What the screen needs | Where I’d start |
| --- | --- |
| One result after generation completes | A regular HTTP response |
| Visible progress and text while generation is running | An AI SDK UI message stream with `useChat` |

This screen displays a text summary. For a program that needs specific fields and types, the [structured output example](/en/posts/openrouter-json-schema-structured-output/) shows how to validate a generated result before using it.

## Use a temporary key for the free router

I created a test key in the **Keys** section of my OpenRouter workspace and set it to expire after an hour. I kept the key on the Next.js server. The browser sent the release notes to the server route, and the server authenticated the request to OpenRouter. This puts the upstream credential in one place and keeps it out of the UI message stream. [Create an OpenRouter key](https://learn.openrouter.ai/courses/first-request/create-an-api-key)

I requested `openrouter/free`, which selects an available free model that supports the request. The model can vary between runs, and free usage is subject to request limits. I kept the requested ID visible above the text area so I could compare it with the model recorded in OpenRouter’s log after the run. [Free models router](https://openrouter.ai/docs/guides/routing/routers/free-router)

## Return UI message events from the server

The route accepted one user message with a non-empty text part of up to 12,000 characters. The text area applied the same length limit. Checking again on the server covered requests made directly to the route. Once the input passed validation, I converted it to the model’s message format and sent it to OpenRouter. I passed the incoming request’s abort signal along so a browser disconnect could signal cancellation to the model call.

The model stream and the browser’s UI stream are two parts of the request. On the server I used `toUIMessageStream` to turn the model output into UI message events, then `createUIMessageStreamResponse` to send those events over HTTP. The React client consumed the SDK’s UI message protocol over server-sent events. The two helpers are standalone functions in AI SDK 7. [Stream protocol](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol) · [AI SDK 7 migration guide](https://ai-sdk.dev/docs/migration-guides/migration-guide-7-0)

## Render arriving text and handle stop

A new run cleared the previous summary and sent only the current input. As events arrived, React’s `useChat` updated the messages. The output panel joined the text parts in the latest assistant message and kept the line breaks. That let me see the start of a bullet before the rest of its sentence arrived. [AI SDK chatbot guide](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot)

I showed **수신 중지** (Stop receiving) while the response was in progress. In an early test, stopping the stream switched the button back to **요약 시작** (Start summary) and the form could submit again. I canceled the default action on the stop click and repeated the test with a mock stream. The request stopped, the partial text stayed visible, and the status read **수신 중지됨** (Stopped).

## Check a real request from start to finish

I submitted the prefilled notes in the local browser at 00:12 KST on December 1, 2026. During **응답 수신 중** (Receiving response), Jekyll’s version and the start of the first bullet appeared in the output panel.

![Local summary demo showing the Jekyll version and an unfinished first bullet while the response streams](/assets/images/2026-12-01/vercel-ai-sdk-streaming.webp)
_Figure 1. The first bullet is visible while the rest of the response is still arriving._

When the stream ended, the status changed to **요약 완료** (Summary complete). The response kept all three changes from the input. It included the Ruby 2.7 minimum, the Liquid feature for selecting lines to highlight, and the addition of three runtime gem dependencies.

![Local summary demo showing all three Jekyll 4.4.0 changes and the completed status](/assets/images/2026-12-01/vercel-ai-sdk-summary-complete.webp)
_Figure 2. The completed run shows one bullet for each change in the notes._

The app showed `openrouter/free` as the requested ID. The OpenRouter request log recorded **Particle-1 (free)** from **Particle AI**. The 196 input tokens, 190 output tokens, and US$0.00 cost are from that single run.

![OpenRouter request log showing Particle-1 from Particle AI with a cost of US$0.00](/assets/images/2026-12-01/openrouter-free-request-log.webp)
_Figure 3. OpenRouter’s log identifies the model and provider that served the request._

## Check the request and the screen separately

The completed summary came from the live free model. I used local checks for the error cases. The route returned 503 when the server key was missing and rejected empty or unsupported messages with 400 before contacting OpenRouter. With a mock rate-limit response, the output panel showed the error and a subsequent request completed. I could check how the app recovered without using another provider request.

- The browser’s Network panel is where I’d check for a `text/event-stream` response. In this run, the opening words of the first bullet appeared before the stream finished.
- The completion status identified when the browser had finished receiving the response. The OpenRouter log identified the model and provider that served it, along with its cost. [OpenRouter error handling](https://openrouter.ai/docs/api_reference/errors-and-debugging)
