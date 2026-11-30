# Next Stop

A board for trains in Germany. Travelers post what they see at a station, with an optional photo, and earn points. Those points open recent reports at that station for 30 minutes. Photos stay hidden with the note until the station is open. Faces in a photo are blurred in the browser before the photo is uploaded.

The map shows the Deutsche Bahn station list from [db-stations](https://github.com/derhuerst/db-stations) 5.0.2 on OpenStreetMap. Reports are shared through Supabase. Sign in with email, a password, and a username. A new account starts with 30 points. The first account is the admin and can switch later accounts between admin and user. There is no live departure feed. The notes shipped with the database are samples.

## Supabase

1. In Supabase, open the SQL editor and run `supabase/schema.sql`. Run it again after this update: it adds report photos, usernames, roles, and the 30-point start, and it still reloads the stations. Photos will not upload until that SQL has been run.
2. Leave Authentication → Providers → Email on. Turn Confirm email off, or a new account cannot enter the board.
3. Copy the project URL and the anon key. In Vercel, use the Next.js preset and add them as environment variables:

```
NEXT_PUBLIC_SUPABASE_URL
NEXT_PUBLIC_SUPABASE_ANON_KEY
```

Redeploy after saving them. Next.js inlines those values at build time. A local copy uses the same lines in `.env`. If those names are missing, `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` are still read at build time.

## Run

```bash
npm install
npm run dev
```

The board follows this browser's light or dark setting. Dark and Light, in the corner or in the header after you sign in, save the other choice.

`npm run stations` rebuilds the station snapshot from the `db-stations` package.

## Check

```bash
npm test
npm run test:browser
```
