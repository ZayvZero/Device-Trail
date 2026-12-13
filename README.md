# Device Trail

Device Trail tracks where every AMP service device is and what has happened to it. A tech scans a unit with their phone and records where it is now. Each device builds up a history (its "trail") of every move, cleaning, repair, photo and document, with who did it and when.

Open the app here: https://zayvzero.github.io/Device-Trail/

## What's in this folder

| File | What it does |
| --- | --- |
| index.html | The app itself. This is the only file people use. |
| sw.js | Lets the app open on a phone with no signal. |
| supabase-setup.sql | Sets up the database from scratch, if it's ever needed. |
| supabase-lock-trail.sql | The rule that keeps device history from being changed. It's already part of the setup file. |
| supabase-sanitize.sql | Old version of the rules. Kept only for history. |

The records (devices, history, logins, photos) are stored in an online database service called Supabase. The app connects to it on its own. There's nothing to install.

## Moving Device Trail to AMP's accounts

Right now the app and the database sit on the Lead Service Technician's personal accounts. Moving them is two transfers. Nothing gets copied or rebuilt, and the app keeps working the whole time.

**Step 1. Move the database.**
AMP creates its own Supabase account (called an organization) and invites the Lead Service Technician to it. He then transfers the project over from the Supabase dashboard. Every device, user, password and photo comes along unchanged. Supabase's instructions: https://supabase.com/docs/guides/platform/project-transfer

**Step 2. Move the app.**
AMP creates a GitHub account. The Lead Service Technician transfers this folder to it. In the folder's Settings, under Pages, turn on publishing from the main branch. The app gets a new web address.

**Step 3. Point password resets at the new address.**
In Supabase, go to Authentication, then URL Configuration. Put the new web address in Site URL and also add it under Redirect URLs.

**Step 4. Set up email for password resets.**
In Supabase, go to Authentication, then Emails, then SMTP Settings, and connect an AMP email account. Without this, Forgot password emails won't reach everyone.

**Step 5. Send everyone the new link.**
Before switching, make sure no one's phone shows a "waiting to upload" count. Anything still waiting stays behind on the old address.

## Giving someone access

Only an admin can create logins. People can't sign themselves up.

1. In Supabase, go to Authentication, then Users, then Add user.
2. Enter their work email and a starting password, and tick auto confirm.
3. Send them the app link and the password. The first time they sign in, the app asks for their name.
4. Have them change the password using Change password at the top of the app.

**To make someone an admin**, open the SQL Editor in Supabase, paste this line with their email in it, and press Run:

```sql
update public.profiles set role = 'admin' where id = (select id from auth.users where email = 'their@email');
```

**When someone leaves AMP**, give their account a new password they don't know. Don't delete the account, because their name is attached to everything they recorded.

## Rules the system enforces

These hold even if someone tries to get around the app.

- Only people with a login can see or change anything.
- Devices can't be deleted.
- A unit coming back from a customer, rep or event stays at Check-in until someone records that it was cleaned (sanitized).
- Device history can't be changed later. The person who made an entry can fix or undo it within 30 minutes.
- Only an admin can make someone else an admin.

## More detail

The full handoff guide covers known issues, the reasons behind how the app works, and the team's decisions. The Lead Service Technician shares it separately.
