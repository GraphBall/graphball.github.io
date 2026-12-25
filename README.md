# Graphball

A graphing-calculator puzzle game. Type functions of x, and a ball rolls along your graphs. Get it past walls, holes in the plane and red zones, through portals, off springy pads and through upside-down gravity, into every target.

Play it at https://graphball.github.io/

- 31 levels in six groups: First Curves, Roadblocks, Trick Shots, New Toys, Twists, Contraptions
- The first level of every group is open from the start; inside a group, each level unlocks when you solve the one before it
- Medals for short solutions: bronze, silver and gold, and the author medal for matching the shortest solution we know of. Every character counts except spaces
- Light sound: a soft tock when the ball lands or knocks into something, a pop for each target, and a few rising notes for each solve, more for a better medal. The speaker button mutes it
- Play as a guest and your progress is saved in your browser, or make an account with a username and password to keep it on any device
- Anonymous play counts show which levels people get stuck on. Each browser gets a random id, never a name, and browsers with Do Not Track send nothing

The whole game, physics included, is the single file `index.html`. Accounts are stored in a Supabase database; `supabase/setup.sql` creates the tables and functions it uses, and `supabase/stats.sql` adds the play counts.
