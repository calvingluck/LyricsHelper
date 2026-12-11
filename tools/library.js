// Exports every file track for the background worker (read-only):
// persistent ID, name, artist, genre, kind, duration, file path, stored plain lyrics,
// and the persistent IDs in the "Needs Lyrics" playlist.
// Usage: osascript -l JavaScript library.js OUT.json
ObjC.import('Foundation');
function run(argv) {
  const m = Application('Music'), lib = m.libraryPlaylists[0];
  const ft = lib.fileTracks;
  const ids = ft.persistentID(), names = ft.name(), artists = ft.artist(), genres = ft.genre(),
        kinds = ft.kind(), durs = ft.duration(), lyrics = ft.lyrics();
  const locs = ft().map(t => { try { return t.location().toString(); } catch (e) { return ''; } });
  const needs = m.userPlaylists.whose({ name: 'Needs Lyrics' });
  const needIds = needs.length && needs[0].tracks.length ? needs[0].tracks.persistentID() : [];
  const songs = ids.map((id, i) => ({ pid: id, name: names[i], artist: artists[i], genre: genres[i],
    kind: kinds[i], duration: durs[i], path: locs[i], lyrics: lyrics[i] || '' }));
  const out = JSON.stringify({ songs, needsLyrics: needIds });
  $.NSString.alloc.initWithUTF8String(out).writeToFileAtomicallyEncodingError(argv[0], true, $.NSUTF8StringEncoding, null);
  return songs.length + ' songs, ' + needIds.length + ' in Needs Lyrics';
}
