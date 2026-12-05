import { mkdir, readFile, writeFile, copyFile } from 'node:fs/promises';

const assets = {
  '/': ['text/html; charset=utf-8', 'index.html'],
  '/app.js': ['text/javascript; charset=utf-8', 'app.js'],
  '/privacy': ['text/html; charset=utf-8', 'privacy.html'],
  '/account.js': ['text/javascript; charset=utf-8', 'account.js'],
  '/style.css': ['text/css; charset=utf-8', 'style.css'],
  '/vt323.ttf': ['font/ttf', 'vt323.ttf'],
  '/VT323-OFL.txt': ['text/plain; charset=utf-8', 'VT323-OFL.txt'],
  '/sky.jpg': ['image/jpeg', 'sky.jpg']
};
for (const [url, [type, file]] of Object.entries(assets)) {
  assets[url] = [type, await readFile('worker/' + file, type.startsWith('text/') ? 'utf8' : 'base64')];
}
const manifest = await readFile('.openai/hosting.json', 'utf8');
const worker = await readFile('worker/index.mjs', 'utf8');
await mkdir('dist/server', { recursive: true });
await mkdir('dist/.openai', { recursive: true });
await mkdir('dist/drizzle/meta', { recursive: true });
await writeFile('dist/server/index.js', worker.replace("import assets from './assets.mjs';", 'const assets = ' + JSON.stringify(assets) + ';'));
await writeFile('dist/.openai/hosting.json', manifest);
for (const file of ['0000_stations.sql', '0001_iphone.sql']) {
  await copyFile('drizzle/' + file, 'dist/drizzle/' + file);
}
await copyFile('drizzle/meta/_journal.json', 'dist/drizzle/meta/_journal.json');
