// Removes songs (by persistent ID) from the "Needs Lyrics" playlist only. Deleting a track
// *of a user playlist* takes it out of that playlist; the song stays in the library.
// Usage: osascript -l JavaScript needs_remove.js PID [PID ...]   (PL env var: test playlist)
ObjC.import('Foundation');
function run(argv) {
  const m = Application('Music');
  const env = ObjC.deepUnwrap($.NSProcessInfo.processInfo.environment);
  const name = env.PL || 'Needs Lyrics';
  const pls = m.userPlaylists.whose({ name: name });
  if (!pls.length) return 'no playlist ' + name;
  const pl = pls[0];
  let removed = 0;
  for (const pid of argv) {
    if (!/^[0-9A-F]{16}$/i.test(pid)) continue;
    const hits = pl.tracks.whose({ persistentID: pid });
    if (hits.length) { hits[0].delete(); removed++; }
  }
  return 'removed ' + removed + ' from ' + name;
}
