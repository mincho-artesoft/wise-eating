# Codex task: Apple, App Store Connect and DNS setup for the AI assistant

Paste everything below the line into Codex.

---

You are setting up the Apple and App Store Connect side, and one DNS record, for the
AI assistant of the iOS app "Ayurveda & Asana Yoga". The code is done and the backend
is already deployed; your part is account configuration. Read
`docs/AI-ASSISTANT-PLAN.md` (sections 5, 8 and 9) in `/Users/minchomilev/work/wise-eating`
first.

Facts:
- App: bundle id `AyurvedaAsanaYoga.Arte-Soft`, team `8293TNMX6S`, App Store app id
  `6800370073`. Version 1.1.2 (build 13) may still be in review: leave it alone.
- Backend: container `ayura-assistant-backend` on the Germany server
  (`root@167.233.158.114`, key `~/.ssh/punch-hetzner`), port 127.0.0.1:3040,
  env file `/opt/ayura-assistant/.env` (root-only; never print it).
- Repo branch `ayurveda-app`; other people work in the same checkout.

## The one rule above all: do not break the live app

- Do not edit, rename, reprice or reorder the existing subscriptions
  (`ayurveda.asana.yoga.noads`, `.advanced`, `.premium` and their `.yearly`
  versions), their group, localizations, offers or review information.
- Do not touch app versions, builds, submissions, the store listing, prices of
  anything that exists, or the app's privacy answers.
- Do not submit anything for review. New in-app purchases stay unsubmitted until
  a later app version that contains the purchase screen is submitted.
- Before each write in App Store Connect, read the current state and stop
  if it is not what this task expects.

## 1. DNS and HTTPS for the backend

1. In Route 53, hosted zone `wonek.com`, add one record:
   `ayura-api.wonek.com  A  167.233.158.114  TTL 300`. Change no other record.
2. When `dig +short ayura-api.wonek.com` returns that address, run on the server:
   `/opt/ayura-assistant/enable-https.sh`. It gets the certificate with certbot
   (webroot), adds the nginx HTTPS site and reloads nginx. Check that
   `https://ayura-api.wonek.com/api/health/ready` answers 200 and that
   `https://assistant-api.wonek.com/api/health/ready` and
   `https://translate-api.wonek.com/api/health/ready` still answer 200.

## 2. Apple Developer account

Create a **DeviceCheck** private key (Certificates, IDs & Profiles → Keys →
   DeviceCheck), named "Ayura assistant DeviceCheck". The API cannot create keys:
   if you cannot do it in the portal, stop and ask Mincho to create it.
   Save the `.p8` as `~/secure/ayura-assistant/AuthKey_<KEYID>.p8` (mode 600) on
   this Mac. Never print its contents, never commit it, never paste it in a message.
   Report only the key id and the file path.

## 3. App Store Connect: AI credit packs (consumables)

Create two in-app purchases, type **Consumable**, for app `6800370073`:

| Product id | Reference name | Display name (en-US) | Description (en-US) | Price |
|---|---|---|---|---|
| `ayurveda.asana.yoga.credits.small` | AI credits 300 | 300 AI credits | Credits for the online assistant: voice, plans and photos. | USD 2.99 (base territory USA, equalized everywhere) |
| `ayurveda.asana.yoga.credits.large` | AI credits 1500 | 1,500 AI credits | More credits for the online assistant: voice, plans and photos. | USD 9.99 |

- Add a Bulgarian (bg) localization too: "300 AI кредита" / "1500 AI кредита",
  "Кредити за онлайн асистента: глас, планове и снимки."
- Available in all territories where the app is available.
- Review note: "Credits are used by the optional online assistant (OpenAI) for
  voice conversations, meal plans and reading a photo of dietary instructions.
  The on-device assistant is free. Credits are consumed on our server."
- No review screenshot now (it is added from the build that contains the screen).
  Leave them in the state App Store Connect gives them; do not submit them.
- Premium (`ayurveda.asana.yoga.premium` and `.premium.yearly`) will include
  500 credits a month. That is server-side only: **do not edit the Premium
  subscriptions in App Store Connect**.

## 4. App Store Server Notifications V2

Read the current Production and Sandbox URLs for app `6800370073`.
- If both are empty, set both to `https://ayura-api.wonek.com/api/app-store/notifications`
  (Version 2), then send a test notification from App Store Connect and confirm
  that the server log shows it: `docker logs --since 5m ayura-assistant-backend`.
- If a URL is already set, change nothing and report what it is.

## 5. The app (repository)

1. In the app target's build settings (Debug and Release) add
   `AYURA_ASSISTANT_BACKEND_URL = https://ayura-api.wonek.com`
   (the Info.plist key `AyuraAssistantBackendURL` already reads it).
2. Build and test on the second Mac: `tools/search-golden/remote.sh run` must end
   with TEST SUCCEEDED and "0 changed" (one build at a time; it is shared).
3. Commit only these files by path (never `git add -A`, never stash or reset),
   ending the message with
   `Co-Authored-By: <your attribution line>`; `git fetch` and rebase before pushing to
   `origin ayurveda-app`. Do not archive or upload a build.

## Report back

In Bulgarian, short: the DNS record and the health checks; the DeviceCheck key id and file path (not the key); the two product ids
and their App Store Connect state; the notification URLs (set or found); the
commit hash; anything you stopped at and why.
