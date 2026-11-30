---
title: "Restoring chat history after a reload with Vercel AI SDK"
description: "Save a Jekyll release summary conversation by chat ID, restore it after reload, and decide when to keep an interrupted response."
date: 2026-12-01 00:50:00 +0900
tags: [ai, typescript, storage, sse]
alt_url: /posts/vercel-ai-sdk-chat-history-persistence/
---

> Save a Jekyll 4.4.0 release-note conversation by chat ID, then load the original input and answer into a fresh chat. I also checked what the store returns after stopping a follow-up response partway through.

> I used Node.js 22.23.3, `ai` 7.0.185, and `@ai-sdk/react` 4.0.190. The test uses the SDK’s `MockLanguageModelV4` for deterministic responses and a JSON file for the conversation store. [AI SDK testing guide](https://ai-sdk.dev/docs/ai-sdk-core/testing)
{: .prompt-info }

## Give the conversation a durable identity

In the [streaming release-note summary](/en/posts/vercel-ai-sdk-openrouter-streaming/), a new request cleared the previous result and sent just the latest input. That matched a form where every submission started a fresh summary. A follow-up like “summarize it again in one line” needs the first release note and the assistant’s previous answer.

I gave the conversation a stable chat ID and used that ID to name its saved history. A fresh `Chat` reads the same record and receives those messages as its initial state. Individual messages also need stable IDs. The client can keep the ID it already created for a user message. The server can supply the assistant’s ID through `generateMessageId`, so the streamed and saved copies of that message share an identity. Keeping these IDs also gives the UI a stable target if a future version lets users edit or regenerate a particular message. [Chat and message IDs](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

## Load the saved UI messages before generating

I store `UIMessage[]`, which holds each message’s role, ID, and parts. These fields let the client render its history after a load. The assistant’s first part in the test was a `step-start` marker. As in the streaming example, I joined the text parts to compare the actual summary. Saving the complete message gives the next screen the same structure.

The client submits the chat ID and the latest user message. The server loads the existing history, appends that message, and checks the combined array with `safeValidateUIMessages`. It then uses `convertToModelMessages` for the model call. It also passes the combined UI messages to `toUIMessageStream` as `originalMessages`. That gives the stream adapter the original conversation and the new turn, so the completion callback can return the whole history plus the new assistant message. [Validate and store UI messages](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

## Save the turn when the answer completes

I chose to save a user request and its completed answer as one turn. The client still displays text fragments while the response is streaming. On the server, the standalone `toUIMessageStream` helper calls `onEnd`. My fixture checks for a `completed` outcome and a finish reason of `stop` before writing the history file. I used both checks because the callback can also run after an abort. [Save messages when a stream ends](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

| Event | What the test store returns |
| --- | --- |
| First summary finishes | The release note and completed assistant response |
| Follow-up is stopped after text arrives | The conversation through the last completed turn |
| A fresh chat loads the same ID | The saved user and assistant messages as its starting history |

This save policy fits the summary exercise. An app that should keep every question can store the user message at submission and attach the answer’s state separately. That design gives a retry screen an explicit question to work from and a way to show that its answer was interrupted.

## Check the restored state and a stopped request

I sent the same Jekyll 4.4.0 input from the earlier posts through the SDK transport. The file contained one user message and one assistant message. A fresh `Chat` with the same ID read the original note and the complete summary from disk, with the same message IDs. The mock model had been called once by that point. The check recreates the persistent state a page can load after a reload.

For the follow-up request, I confirmed that the model received the roles in order: user, assistant, user. The mock produced one fragment and waited. After the fragment appeared in the client’s message state, I called `stop()`. The server callback reported `aborted`. Reading the file again restored the two messages from the completed turn. [Mock model and stream testing](https://ai-sdk.dev/docs/ai-sdk-core/testing)

## Resume an active stream when the product needs it

This example restores the last saved view of a conversation. Reconnecting to an in-progress SSE stream calls for an active stream ID, a store for replayable events, and a route for the client to reconnect. With that setup, a client-side `stop()` may simply close the current connection. If users also need to cancel the generation, the backend should provide an explicit way to stop the active work. [Resume streams in AI SDK UI](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams)

- On a shared service, check the server-authenticated user’s access to the chat before reading or writing its messages.
- If requests can overlap for one chat, choose how the store handles two attempts to update the same history. A revision check or transaction can protect a newer write.
- Test a reload after a completed answer and after an interrupted answer. Check the initial message state and the saved records for each case.

