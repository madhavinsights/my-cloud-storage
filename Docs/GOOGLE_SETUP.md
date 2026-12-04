# Google Cloud setup

My Cloud Storage signs in with Google's desktop flow: the system browser opens, you approve access, and Google redirects to a temporary listener on `127.0.0.1`. The app uses PKCE. Tokens are stored in the macOS Keychain.

## 1. Create a project and enable the Drive API

1. Go to <https://console.cloud.google.com/> and create a project, for example "My Cloud Storage".
2. Open APIs & Services › Library, search for **Google Drive API** and click **Enable**.

## 2. Configure the OAuth consent screen (Google Auth Platform)

1. Open Google Auth Platform › Branding. Set the app name, a support email, and a developer contact email.
2. Under Audience, choose **External** (for personal Google accounts) or **Internal** (Workspace only).
3. Under Data Access › Add or remove scopes, add these scopes:
   - `openid`
   - `.../auth/userinfo.email`
   - `.../auth/drive` (See, edit, create, and delete all of your Google Drive files)

The app requests nothing else. It has **no** Gmail scope and **no** Google Photos scope, so it cannot read mail or the Photos library.

## 3. Create the OAuth client

1. Open Google Auth Platform › Clients › Create client.
2. Application type: **Desktop app**.
3. Copy the client ID and client secret into `Config/Google.xcconfig`:
   ```
   GOOGLE_CLIENT_ID = 1234567890-abc.apps.googleusercontent.com
   GOOGLE_CLIENT_SECRET = GOCSPX-...
   ```
   For installed apps, Google does not treat the desktop "client secret" as confidential; PKCE protects the sign-in. Keep `Google.xcconfig` out of source control anyway (it is in `.gitignore`).

You do not need to register a redirect URI. Desktop clients accept loopback redirects on any port.

## 4. Test users and publishing — important

- While the app's audience is in **Testing**, only the test users you list (up to 100) can sign in. **Refresh tokens expire after 7 days**, so every account would need reconnecting weekly.
- `drive` is a **restricted scope**. To publish to Production for anyone, Google requires verification and, for restricted scopes, a security assessment.
- For personal use with your own accounts, you can set Publishing status to **In production** without completing verification. Users then see an "unverified app" warning (Advanced › Go to … (unsafe)), and refresh tokens no longer expire after 7 days. Google limits unverified apps to 100 users.

## 5. Workspace accounts

If an account belongs to a Google Workspace organisation, its admin may need to allow the app under Admin console › Security › API controls › App access control. Ownership transfer between accounts in different organisations, or between a Workspace account and a personal account, is usually blocked by Google. In those cases the app falls back to copy-then-Trash.
