# Next Stop

A board for trains in Germany. Travelers post what they see at a station, with an optional photo, and earn points. Reports and photos are free to read. Points buy a discount at the station or on the train. Shops are not signed up; the code is what you show. A misleading vote can take points away. Levels follow the points you earn, and spending a discount does not change the level. Faces in a photo are blurred in the browser unless the poster turns that off after a confirmation.

The map shows the Deutsche Bahn station list from [db-stations](https://github.com/derhuerst/db-stations) 5.0.2 on OpenStreetMap. Each station lists nearby places to eat or drink from OpenStreetMap. Reports, station talk, train talk, and messages between people are shared through Supabase. Sign in with email, a password, and a username. A new account starts with 30 points. The first account is the admin and can switch later accounts between admin and user. The board is in English and German. There is no live departure feed. The notes shipped with the database are samples.

## Supabase

1. In Supabase, open the SQL editor and run `supabase/schema.sql`. Run it again after this update: reading stays free, points buy a discount, and the script adds standing, votes, threads, and the station list. Photos and talk will not work until that SQL has been run.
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
