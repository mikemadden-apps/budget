# Budget

A personal replacement for Monarch / Mint on iPhone, iPad and Mac (the Mac
runs the iPad app via TestFlight):

- **Bank data** from Plaid (free Trial plan, for spending accounts) and
  SimpleFIN Bridge ($15/yr, for investments, 529s, mortgage and anything else)
- **Budgets** set from your real spending: a typical (median) month for
  steady categories, a yearly total for lumpy ones (travel, insurance,
  tuition), and typical monthly income (Budget tab → wand)
- **Transactions** with search, Monarch-style categories, notes, hiding,
  and **rules** ("always categorize X as Y", rename, hide)
- **Auto-categorizing**: your rules, then what you (or Monarch) called that
  merchant before, then Plaid's category
- **Card payments** are filed as transfers, not spending: by the bank's label,
  or by matching a withdrawal to the same amount arriving on a card. Mark
  one-time moves like a rollover with "This is a transfer"
- **Recurring** bills, subscriptions and income, detected automatically
- **Overview charts**: investments (total, trend and each account),
  spending pace against last month, income and spending by month, top categories
- **Net worth** with a daily balance history and manual accounts (house)
- **Monarch import** of your full categorized history (CSV export)
- **Shared household** with another iCloud user, synced by CloudKit; no server

## How data flows

There's no server. Your Plaid client ID/secret, the Plaid access tokens and
the SimpleFIN access link are kept in **iCloud Keychain** on your devices,
never in this repo or in the shared household. Your iPhone or Mac calls
Plaid and SimpleFIN directly, writes the results into Core Data, and CloudKit
syncs that to your other devices and to the person you share with. Their
devices show the same data but don't fetch from banks themselves.

Plaid's free **Trial** plan allows **10 bank logins, ever** (removing one
doesn't free a slot). Re-authenticating a broken login (Settings →
Connections → Reconnect) does not use a slot. The app counts how many you've
used. Use **Sandbox** (Settings → Plaid → Environment) to try things for free
with Plaid's test bank (`user_good` / `pass_good`).

## Setup

Uses the same signing secrets as your other apps, set on the
`mikemadden-apps` organization: `TEAMID`, `GH_PAT`, `FASTLANE_KEY_ID`,
`FASTLANE_ISSUER_ID`, `FASTLANE_KEY`, `MATCH_PASSWORD`, plus the
`Match-Secrets` repository.

> **In the names below, replace `ABCDE12345` with your own 10-character team
> ID** (developer.apple.com → Account → Membership details → Team ID). Type
> the real ID, not the letters shown here: the app expects
> `iCloud.com.<your team ID>.budget` exactly.

### 1. Register the app

1. **Actions → 1. Add identifier → Run workflow.** Registers
   `com.ABCDE12345.budget` with iCloud, Push and Associated Domains.
2. On [developer.apple.com](https://developer.apple.com/account/resources/identifiers/list/cloudContainer)
   → Identifiers, switch the filter to **iCloud Containers**, click **+**, and
   create `iCloud.com.ABCDE12345.budget`.
3. Back on **App IDs**, open `com.ABCDE12345.budget`, make sure **iCloud** and
   **Associated Domains** are ticked, click iCloud's **Configure**, tick the
   `iCloud.com.ABCDE12345.budget` container, **Save**.
4. **Actions → 1. Add identifier** again, so the profile includes the container.
5. **App Store Connect → Apps → + → New App**: iOS, name "Budget" (or
   anything free), bundle ID `com.ABCDE12345.budget`, any SKU.

### 2. Plaid redirect page (for Chase, Capital One, Amex, PNC…)

Banks that use OAuth send you back to the app through a universal link.

1. **Actions → 3. Publish Plaid redirect page → Run workflow.** It creates
   `mikemadden-apps/mikemadden-apps.github.io` if needed and publishes
   `/.well-known/apple-app-site-association` and `/budget/plaid/`.
2. In the [Plaid Dashboard](https://dashboard.plaid.com) → Developers → API →
   **Allowed redirect URIs**, add `https://mikemadden-apps.github.io/budget/plaid/`.

### 3. One-time iCloud setup (needs Xcode, once)

Same as the To-Do app: TestFlight builds use CloudKit's Production
environment, which needs the record types deployed.

1. On the Mac: `brew install xcodegen`, then in this repo `xcodegen generate`
   and open `Budget.xcodeproj`.
2. **Budget** target → Signing & Capabilities → pick your team.
3. Run on **My Mac (Designed for iPad)** or your iPhone. The scheme sets
   `INIT_CLOUDKIT_SCHEMA=1`, which creates the record types in Development.
   Then, in that copy of the app, create a household and tap
   **the gear on Overview → Share with family** once (close the share sheet when it
   appears). That creates the `cloudkit.share` type that sharing needs; it
   can't be added by hand in the console. Then quit.
4. [CloudKit Console](https://icloud.developer.apple.com/) →
   `iCloud.com.ABCDE12345.budget` → Schema → check for `CD_Household`, `CD_Txn`,
   `CD_Account`, `CD_BudgetCategory`, `CD_BankConnection`, `CD_Rule`,
   `CD_BalanceSnapshot`, `CD_RecurringMark` and `cloudkit.share` → **Deploy Schema Changes…** to
   Production.

If the data model changes, repeat 3–4.

### 4. Build to TestFlight

**Actions → 2. Build to TestFlight → Run workflow** (about 10 minutes; it
also rebuilds every Sunday so builds never expire). Add yourself and Mindy to
an internal testing group in App Store Connect → TestFlight.

**0. Check build** compiles on every push without signing.
**5. Screenshots** runs the app with fake data in the Simulator.

## Using it

1. Open the app → **Create household**. Settings is the gear on the Overview tab.
2. **Settings → Plaid**: paste your `client_id` and Production secret → Save.
3. **Accounts → + → Link a bank or card (Plaid)** for each spending login
   (Ally, Chase, Mindy's Chase, Capital One, Amex, PNC).
4. **Accounts → + → Connect SimpleFIN**: paste a Setup Token from
   bridge.simplefin.org. SimpleFIN accounts count toward net worth; turn on
   **Include in budgets** on any whose spending you want tracked.
5. **Settings → Import Monarch transactions**: pick the CSV from Monarch
   (Settings → Data → Export transactions). History for accounts that are
   now linked is matched by last 4 digits; live data takes over from the
   day it starts.
6. **Budget → wand**: review the suggested budgets and Apply.
7. **the gear on Overview → Share with family**: send Mindy the invitation.
8. Add a **manual account** (type Property) for the house. On its page:
   paste your home's **Zillow** and/or **Redfin** link and tap **Check** to
   read the Zestimate / Redfin Estimate into the balance; and, for automatic
   monthly updates, add the address and a free **RentCast** API key
   (rentcast.io/api, 50 requests/month; the app uses about one a month).

## Notes

- Bank sync runs when you open the app (at most hourly) and on pull to
  refresh. SimpleFIN refreshes at most every 6 hours (it allows about one
  update a day).
- Plaid transactions come with up to 2 years of history on first link.
- Splitting transactions, per-month budget overrides, savings goals and
  investment holdings aren't built yet.
