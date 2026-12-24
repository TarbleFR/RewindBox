// Assembles the static site of RewindBox on GitHub Pages: node site.mjs <output directory>
// The Cast receiver lives under cast/ (the Receiver Application URL ends in /cast/);
// the NeoPlay protocol, SPS and audio modules are the Windows receiver's own files.
// The root, privacy/ and terms/ pages serve the RewindBox homepage and OAuth legal pages.
import { mkdirSync, copyFileSync, writeFileSync, rmSync, existsSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const shared = join(here, '..', 'neoplay-receiver');
const pages = join(here, 'pages');
const logo = join(here, '..', '..', 'assets', 'images', 'rewindbox-logo.png');
const output = process.argv[2];
if (!output) { console.error('usage: node site.mjs <output directory>'); process.exit(2); }
const own = ['index.html', 'receiver.mjs', 'frames-engine.mjs', 'mp4-engine.mjs', 'stream-packets.mjs'];
const borrowed = ['protocol.mjs', 'h264-sps.mjs', 'audio-ring.mjs', 'audio-worklet.mjs'];
rmSync(output, { recursive: true, force: true });
mkdirSync(join(output, 'cast'), { recursive: true });
for (const name of own) copyFileSync(join(here, name), join(output, 'cast', name));
for (const name of borrowed) copyFileSync(join(shared, name), join(output, 'cast', name));
mkdirSync(join(output, 'privacy'), { recursive: true });
mkdirSync(join(output, 'terms'), { recursive: true });
copyFileSync(join(pages, 'index.html'), join(output, 'index.html'));
copyFileSync(join(pages, 'privacy.html'), join(output, 'privacy', 'index.html'));
copyFileSync(join(pages, 'terms.html'), join(output, 'terms', 'index.html'));
if (existsSync(logo)) copyFileSync(logo, join(output, 'logo.png'));
writeFileSync(join(output, '.nojekyll'), '');
console.log(`site: ${own.length + borrowed.length} files in ${join(output, 'cast')}, plus root/privacy/terms pages`);
