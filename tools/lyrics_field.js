// Reads or writes the plain "lyrics" field of ONE library song, found by persistent ID.
// Text goes through files (UTF-8), never the command line.
//   osascript -l JavaScript lyrics_field.js get PID OUT.json
//   osascript -l JavaScript lyrics_field.js set PID IN.txt EXPECTED_NAME OUT.json
// "set" refuses unless the song's name is exactly EXPECTED_NAME (guards against writing to
// the wrong song), then reads the field back into OUT.json so the caller can verify it.
ObjC.import('Foundation');
function readText(p) {
  const s = $.NSString.stringWithContentsOfFileEncodingError(p, $.NSUTF8StringEncoding, null);
  if (s.isNil()) throw new Error('cannot read ' + p);
  return ObjC.unwrap(s);
}
function writeJSON(p, obj) {
  const ok = $(JSON.stringify(obj)).writeToFileAtomicallyEncodingError(p, true, $.NSUTF8StringEncoding, null);
  if (!ok) throw new Error('cannot write ' + p);
}
function find(m, pid) {
  if (!/^[0-9A-F]{16}$/i.test(pid)) throw new Error('bad persistent ID');
  const hits = m.libraryPlaylists[0].tracks.whose({ persistentID: pid });
  if (hits.length !== 1) throw new Error('song not found (' + hits.length + ' matches)');
  return hits[0];
}
function info(t) {
  return { pid: t.persistentID(), name: t.name(), artist: t.artist(), kind: t.kind(), lyrics: t.lyrics() || '' };
}
function run(argv) {
  const m = Application('Music');
  const [cmd, pid] = argv;
  if (cmd === 'get' && argv.length === 3) {
    writeJSON(argv[2], info(find(m, pid)));
    return 'ok';
  }
  if (cmd === 'set' && argv.length === 5) {
    const t = find(m, pid);
    if (t.name() !== argv[3]) throw new Error('song name is "' + t.name() + '", expected "' + argv[3] + '"');
    t.lyrics = readText(argv[2]);
    delay(0.5);
    writeJSON(argv[4], info(find(m, pid)));
    return 'ok';
  }
  throw new Error('usage: get PID OUT | set PID IN NAME OUT');
}
