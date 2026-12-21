---
title: "Google AI Studio API key setup, free Gemini tier, and $10 credits"
description: "Create a Google AI Studio API key on the Free Tier, test Gemini Flash-Lite, claim monthly $10 Google AI Pro credits, and fix 402/429 errors."
date: 2026-03-05 12:00:00 +0900
tags: [gemini, ai, configuration, rest-api]
alt_url: /posts/google-ai-studio-api-key-developer-credits/
---

> You can generate a free Gemini API key in Google AI Studio and send your first request without attaching a billing card. If you subscribe to Google AI Pro, claim the monthly $10 Cloud credit inside AI Studio and apply it to eligible Gemini API usage on a billed project.

> This guide reflects the December 5, 2026 documentation. Google announced in-product credit redemption and Cloud Billing setup on November 13. [Google's announcement](https://blog.google/innovation-and-ai/technology/developers-tools/google-cloud-credits-gdp-ai-studio/)
{: .prompt-info }

## Choosing where to start

| What you want to do | Where to start | What to check |
| :--- | :--- | :--- |
| Try a prompt in the browser | Open Chat in Google AI Studio and select a model. | Linking a paid project key to use paid features incurs charges on that key. |
| Call Gemini from your code | Use an API key from a Free Tier project and pick a model with free pricing. | Model quotas apply. Some free projects require device verification. |
| Use an existing Google AI Pro benefit | Claim the monthly $10 Cloud credit in AI Studio. | Link the project to the billing account that receives the credit. Prepay accounts need a positive balance. |

I start in Chat when all I need is a prompt result. When I need to wire Gemini into an application, I make the first request with a Free Tier key. The API's free allocation is governed by model and project limits. Those can include requests per minute, input tokens per minute, and requests per day. Two keys in the same project share its limits. Check the project and model in AI Studio to see the quota available to you. [Billing FAQ](https://aistudio.google.com/docs/billing#is-AI-Studio-free) · [Rate limits](https://aistudio.google.com/docs/rate-limits)

**When not to use the Free Tier**: Don't use a Free Tier key for workloads containing customer PII, proprietary code, or internal documents, or for production traffic that needs predictable concurrency. Under unpaid terms, inputs and outputs may be used to improve Google products (outside regional exceptions such as the EEA, Switzerland, and the UK), and hitting project-level RPM/RPD caps immediately returns `429 RESOURCE_EXHAUSTED`.

## Making a Free Tier API call

1. Open **Projects** in AI Studio and confirm the project you want to use shows `Free Tier`. New users can start with the default project AI Studio creates after they accept the terms.
2. Open **API keys** and select or create a key in that project. New keys in AI Studio are authorization keys with a default restriction to the Generative Language API.
3. If the project shows **Verification needed**, complete device verification from the Projects page. Verification applies at the project level. [AI Studio API keys](https://aistudio.google.com/api-keys) · [Key management](https://aistudio.google.com/docs/api-key) · [Project verification](https://aistudio.google.com/docs/verification)

This sample sends a plain text prompt to `gemini-3.5-flash-lite`. The model's **Standard → Free Tier** pricing lists free input and output. Check the relevant pricing rows before changing the model or enabling Search grounding. Use a public prompt or dummy data for the exercise. Google may use unpaid input and output to improve its products, with exceptions in some regions. [Flash-Lite pricing](https://aistudio.google.com/docs/pricing#gemini-3.5-flash-lite) · [Unpaid Services terms](https://aistudio.google.com/docs/terms#data-use-unpaid)

In Bash or Zsh, run the first line, paste your key, and press Enter. The terminal hides what you type. The second line exports the variable for local use. Keep the value out of Git and client-side JavaScript.

```bash
read -rs GEMINI_API_KEY
export GEMINI_API_KEY
```

Run this command with `curl` 7.76.0 or later. It sends the API key in the `x-goog-api-key` header and prints the response body. [Gemini API quickstart](https://aistudio.google.com/docs/quickstart)

```bash
curl --fail-with-body -sS \
  -H "x-goog-api-key: ${GEMINI_API_KEY:?Set GEMINI_API_KEY first}" \
  -H 'Content-Type: application/json' \
  --data '{"contents":[{"parts":[{"text":"Reply with OK."}]}]}' \
  'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent'
```

On success, look in `candidates[].content.parts[].text` for the model's reply. `usageMetadata.totalTokenCount` gives the token count recorded for that request. With a local mock server, the command printed the body and exited with `0` on HTTP 200. It kept the error JSON and exited with `22` on HTTP 429. The **Rate limits** page shows the quotas for your real project. [Response fields](https://aistudio.google.com/api-reference/generate-content) · [AI Studio Rate limits](https://aistudio.google.com/rate-limit)

## Claiming the monthly $10 in AI Studio

Google AI Pro includes **US$10 in monthly Cloud credits** for the primary subscriber through the Google Developer Program. The benefit is personal to the subscriber. Grants follow the date you first activated the developer benefit, and each grant stays valid for 12 months from issue. For a local-currency billing account, Google converts the amount at redemption. [Google AI Pro benefits](https://support.google.com/googleone/answer/14534406) · [Developer Program credit FAQ](https://developers.google.com/profile/help/benefits#google-cloud-credits)

1. Sign in to AI Studio with the Google account that holds your Google AI Pro subscription.
2. Open the credit indicator in the left navigation. If there are credits to claim, choose **Redeem and Continue** in the **Claim Google Cloud Credits** dialog.
3. Follow the prompts to link or create your Google Developer Program profile and select a **Cloud Billing account**. The flow supports billing setup and automatic application of future monthly grants. [AI Studio's claim guide](https://aistudio.google.com/learn/claim-google-ai-plan-credits-in-ai-studio)
4. If the project is on the Free Tier, open **Projects → Billing Tier → Set up billing** and select the account that received the credit. Confirm the project is linked, then open **Usage and billing → Billing** to see the available GCP credits. [Linking billing to a project](https://aistudio.google.com/docs/billing#setup-billing) · [AI Studio Billing](https://aistudio.google.com/billing)

When your account has credits to claim, **Claim your credits → Open AI Studio** in Google's guide also opens the claim screen. The AI Studio sidebar shows a claim card when credits are available to redeem or a balance after redemption. [Google's claim guide](https://aistudio.google.com/learn/claim-google-ai-plan-credits-in-ai-studio)

![Claim your credits card in Google's official guide with the Open AI Studio button highlighted](/assets/images/2026-12-05/ai-studio-credit-claim-guide.webp)
_Figure 1. Choose **Open AI Studio** in Google's claim guide to open the redemption screen._

![Google AI Studio Billing menu and the highlighted eligible GCP credits indicator](/assets/images/2026-12-05/ai-studio-gcp-credit-balance-en.webp)
_Figure 2. Open **Billing** in AI Studio, then select **eligible GCP credits** at the top to view credit details. The account and balance are hidden._

If no claim option appears, check the signed-in account and visit **My Benefits** in the Developer Program. When you apply a credit there, **Always use this billing account** applies future grants to the same account automatically. Check which account pays for your project before accepting the grant. Google prevents transfers of credits after application. [My Benefits](https://me.developers.google.com/benefits) · [Credit application and auto-redemption FAQ](https://developers.google.com/profile/help/benefits#google-cloud-credits)

## Checking Prepay and actual charges

On **Prepay**, first buy at least **US$5 or the local currency equivalent** in prepaid credits. The AI Studio purchase screen shows the minimum for your account. While the prepaid balance is positive, eligible Cloud credits cover Gemini API usage first. At a zero prepaid balance, Google stops applying those credits. A key from the billed project can then return `402 Payment Required` even while a monthly grant remains. The Billing screen shows prepaid and promotional balances. Check the auto-reload setting there too. [Buying prepaid credits](https://aistudio.google.com/docs/billing#purchase-prepay) · [Cloud credits and Prepay](https://aistudio.google.com/docs/billing#cloud-credits-prepay)

> **For example, if you add ₩16,000**, that amount goes into your purchased Prepay balance. The monthly $10 promotional credit appears separately. **Billing → Buy credits** shows the minimum for your region and tier. If your Prepay balance is still positive when your next grant arrives, you can use that grant for eligible API charges. [Account-specific purchase minimum](https://aistudio.google.com/docs/billing#purchase-prepay)
{: .prompt-info }

`serviceTier: standard` describes how the API processes a request. Both Free Tier and Paid Tier use Standard pricing rows, so use Billing to check credit application. The $10 grant offsets eligible charges. If the experimental project spend cap is available, you can set it to limit spending. Allow for the delay before Google enforces it. The current Cloud Welcome credit excludes Gemini API charges. [Billing FAQ](https://aistudio.google.com/docs/billing#cloud-credits) · [Project spend caps](https://aistudio.google.com/docs/billing#project-spend-caps)

## Diagnosing a blocked request

| What you see | What to check |
| :--- | :--- |
| `403` with `FREE_TIER_VERIFICATION_REQUIRED` | Open **Projects** and finish device verification. |
| `429 RESOURCE_EXHAUSTED` | In **Rate limits**, check the project and model the request used. |
| `402 Payment Required` | For a Prepay project, check the linked account and its prepaid balance in **Billing**. |
| The API replies, but no charges appear | Check the call in **Usage** and the cost in **Billing** or **Spend**. Cloud Billing costs can take more than 24 hours to appear. |

Check that the dashboard project matches the project that issued your key. That connects the response, usage, and billing details to the same request path. Use the same environment variable pattern when adding the key to a Spring service. [Gemini API errors](https://aistudio.google.com/docs/api-errors) · [Billing data delay](https://aistudio.google.com/docs/billing#delayed-billing) · [Using Google GenAI with Spring AI ChatClient](/en/posts/spring-ai-google-genai-chat-client/)

## Frequently asked questions

### Does creating multiple API keys increase the Free Tier quota?

No. Requests per minute (RPM), tokens per minute (TPM), and requests per day (RPD) are enforced per **model and project**. Additional API keys created inside the same project share the exact same quota pool. Daily request limits (RPD) reset at midnight Pacific Time. [Rate limits](https://aistudio.google.com/docs/rate-limits)

### Can I pay for Gemini API usage with the $300 Google Cloud Welcome credit?

No. The general Google Cloud Welcome free-trial credit does not cover Gemini API billing. It is separate from the monthly $10 Google Developer Program Cloud credit included with an individual Google AI Pro subscription, and that monthly benefit cannot be shared across a family group. [Billing FAQ](https://aistudio.google.com/docs/billing#cloud-credits)

### Does Google train on prompts sent with a Free Tier API key?

Under the unpaid terms, Google may use Free Tier inputs and outputs to improve its products, so keep personal or proprietary data out of free-tier tests (residents in the EEA, Switzerland, and the UK have regional exceptions). Under the paid terms, Google does not use inputs or outputs to improve products, though limited logging still applies for abuse detection. [Unpaid terms](https://aistudio.google.com/docs/terms#data-use-unpaid) · [Paid terms](https://aistudio.google.com/docs/terms#data-use-paid)

### Does `serviceTier: standard` in the response mean I was billed?

No. `serviceTier: standard` only indicates the default request-processing tier, and both Free Tier and Paid Tier pricing tables list Standard rows. Confirm actual charges and credit consumption in AI Studio **Billing** or Cloud Billing Reports instead of inspecting response metadata.

## API key security caveats, checklist, and references

Before moving a Gemini API key from a local shell into a backend service or CI pipeline, guard against these common operational mistakes:

> Never embed an API key in browser JavaScript, mobile app bundles, or Git commit history. If a key tied to a billed project leaks, unauthorized requests can drain your monthly credits and consume prepaid funds or trigger charges on your payment method. Inject keys strictly through server-side environment variables or a secret manager, and revoke and rotate the key in AI Studio immediately if you suspect exposure.
{: .prompt-warning }

- **Separate sandbox and production projects**: Keep a dedicated `Free Tier` project for local experiments and a separate billed project for production. Attaching billing to a project upgrades every existing key in that project to the Paid Tier.
- **Verify the billing account before redeeming**: Once a monthly Google AI Pro Cloud credit is applied to a Cloud Billing account, it can't be transferred to another account. Match the billing account ID against your target project before accepting the grant.
- **Watch for a zero Prepay balance**: On Prepay accounts, letting the prepaid balance hit zero halts promotional credit redemption and triggers `402 Payment Required` errors even when monthly credits remain.

### Pre-integration checklist

- [ ] Store the key in an environment variable (`GEMINI_API_KEY` or `SPRING_AI_GOOGLE_GENAI_API_KEY`) and confirm local `.env` files are listed in `.gitignore`.
- [ ] Keep PII and proprietary inputs out of Free Tier requests; use public or dummy payloads for unpaid testing.
- [ ] Confirm in AI Studio **Projects** and **Billing** that your key belongs to the intended project and billing account.
- [ ] On Prepay accounts, verify the prepaid balance stays above zero and configure project spend caps or billing alerts where available.

Official documentation references:

{% linkpreview "https://aistudio.google.com/docs/billing" %}

{% linkpreview "https://aistudio.google.com/docs/rate-limits" %}
