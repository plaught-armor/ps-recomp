const TRY = { name: "try-bof4", free: [] };
// Where a build keeps what it keeps in the browser. Every page of an origin
// shares one store, so a second build of the player on the same site (a test
// version in a folder beside the normal one) would list, change and remove
// the normal one's discs and saves. Such a build has names of its own for
// all of it: web/build.sh writes TRY at the top of this file, {name, free}
// for a test version (web/try.js; WEB_TRY there), null for the player.
//
// All that is kept, and what gives it its name:
//   OPFS                discs, /data, journals, states: under opfsRoot()
//   localStorage, sessionStorage, Web Locks, the disc pictures' cache: own()
//   the build's cache   web/sw.js, by TRY's name, which it gets as OWN
//   the service worker  its folder is its scope
//   the installed app   the manifest's id, written by web/build.sh
// There is no other database and no cookie.
export { TRY };

export const own = (name) => (TRY ? `${TRY.name} ${name}` : name);

export async function opfsRoot() {
	const root = await navigator.storage.getDirectory();
	return TRY ? root.getDirectoryHandle(TRY.name, { create: true }) : root;
}
