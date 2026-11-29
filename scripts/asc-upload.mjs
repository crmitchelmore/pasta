import { readFileSync } from 'node:fs';
import { inspectUpload, uploadURL } from './vendor/app-ci/wait.mjs';

// The two commands let the shell reuse its authenticated request and polling deadline.
const [command, app, version, build] = process.argv.slice(2);
const target = { app, version, build };
try {
  if (command === 'url') {
    console.log(uploadURL(target).href);
  } else if (command === 'inspect') {
    const result = inspectUpload(JSON.parse(readFileSync(0, 'utf8')), target);
    if (result.warnings) console.error('Apple upload warnings:', result.warnings);
    console.log(result.id ? `VALID ${result.id}` : result.state);
  } else {
    throw Error('Expected url or inspect');
  }
} catch (error) {
  console.error(`::error::${error.message}`);
  process.exitCode = 1;
}
