# Reddit Alert

An iOS/macOS app that sends push notifications when new Reddit posts match keywords you configure.

## Overview

- **iOS/macOS app** — SwiftUI + SwiftData. Subscribe to subreddits with optional keyword filters. Notifications arrive via APNs.
- **Python server** — FastAPI backend running on a VPS. Polls Reddit's API on a configurable interval, matches posts against keyword rules, and delivers push notifications through Apple's APNs.

## How it works

1. The app registers its APNs device token with the server on first launch.
2. The user configures subreddits and optional keywords in the app; the config syncs to the server.
3. The server polls `reddit.com/r/<subreddit>/new.json` on each subreddit's configured interval.
4. When a new post title matches a keyword (or "any post" mode is enabled), the server sends an APNs push to all subscribed devices.

## Server setup

```bash
cd server
python -m venv venv && source venv/bin/activate
pip install -r requirements.txt

# Required environment variables
export API_KEY=...          # shared secret between app and server
export SESSION_SECRET=...   # session cookie signing key (random 64-char hex)
export DASHBOARD_USER=...   # dashboard login username
export DASHBOARD_PASS=...   # dashboard login password
export TOTP_SECRET=...      # base32 TOTP secret for 2FA (generate with pyotp.random_base32())

# APNs credentials — create apns.json from the template:
cp apns.example.json apns.json  # fill in your key_id, team_id, bundle_id, key_file path

uvicorn app:app --host 0.0.0.0 --port 8787
```

### APNs setup

You need an Apple Developer account with push notification capabilities. The server expects an `apns.json` file:

```json
{
  "key_id": "YOUR_KEY_ID",
  "team_id": "YOUR_TEAM_ID",
  "bundle_id": "your.app.bundle.id",
  "key_file": "../keys/AuthKey_YOURKEYID.p8"
}
```

## iOS app setup

1. Open `Reddit.notifications/Reddit.notifications.xcodeproj` in Xcode.
2. Set your API key in `Reddit_notificationsApp.swift` (`apiKey` constant).
3. Set the server URL in `Reddit_notificationsApp.swift` (`register(defaults:)` call).
4. Set your team and bundle identifier in the project settings.
5. Enable Push Notifications capability.

## Personal use

This app is designed for personal use. It uses the Reddit public JSON API and sends notifications only to devices you register.
